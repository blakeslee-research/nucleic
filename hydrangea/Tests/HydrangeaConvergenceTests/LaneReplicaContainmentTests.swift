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

    static func fileEntry(_ text: String) -> (LaneEntry, Data) {
        let data = Data(text.utf8)
        return (
            LaneEntry(
                kind: .file, size: UInt64(data.count), digest: HydrangeaLaneKey.digest(data),
                chunks: [Stream.key.chunkID(data)]),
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

    /// The open descriptors of this process (`/dev/fd`; on Linux a link to `/proc/self/fd`).
    static func openDescriptorCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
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

    /// Protects the same precheck for `.delete`. Without it `remove` → `inspect` (`lstat` through the link) finds a
    /// regular file and unlinks `outside/secret.txt`.
    @Test func aDeleteThroughALinkedDirectoryRemovesNothingOutside() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)

        try bench.send([.delete(path: "l/secret.txt"), .delete(path: "l/sub/inner.txt")])

        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, "l/secret.txt", .delete)
        Self.expectRefused(bench, "l/sub/inner.txt", .delete)
        // The link itself is lane content and stays.
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bench.path("l")) == bench.outside.path)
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

    /// Protects `tree.refusal(to)` in `LaneReplica.refusal(of:)`. Without it `rename(2)` puts the tree's `a.txt`
    /// into the outside directory.
    @Test func aRenameWhoseDestinationIsBelowALinkPutsNothingOutside() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (op, data) = Self.write("a.txt", "mine\n")
        try bench.send([op], bytes: [data])
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)

        try bench.send([.rename(from: "a.txt", to: "l/a.txt")])

        #expect(Self.snapshot(bench.outside) == before)
        #expect(FileManager.default.contents(atPath: bench.path("a.txt")) == data)
        #expect(bench.replica.state.entries["a.txt"] != nil)
        Self.expectRefused(bench, "a.txt", .renameSource)
        Self.expectRefused(bench, "l/a.txt", .renameTarget)
    }

    /// Protects the creating walk of `LaneTreeGate.openParent`: a missing directory is made with `mkdirat` only after
    /// its parent was opened `O_DIRECTORY | O_NOFOLLOW`. Without it (the old
    /// `createDirectory(withIntermediateDirectories:)`), `outside/made/deeper` is created.
    @Test func aDirectoryCreationThroughALinkMakesNothingOutside() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("l/made/deeper/f.txt", "f\n")
        try bench.send([op, .symlink(path: "l/made/link", target: "/")], bytes: [data])

        #expect(Self.snapshot(bench.outside) == before)
        #expect(!FileManager.default.fileExists(atPath: bench.outside.appendingPathComponent("made").path))
        Self.expectRefused(bench, "l/made/deeper/f.txt", .overwrite)
        Self.expectRefused(bench, "l/made/link", .overwrite)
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

    /// Missing test 2: a reset whose listing names a path below a link completes, with that path held and nothing
    /// backed up or written outside. Protects `catch is LaneTreeRefusal { refused.insert(path) }` in `prepareReset`
    /// (phase 1 skips it: no backup, no block) and the refusal in `apply` for phase 2 (it is held, its entry keeps the
    /// pre-image, nil here). Without them phase 1 backs up `outside/secret.txt` and phase 2 overwrites it.
    @Test func aResetWhoseListingNamesAPathBelowALinkHoldsItAndCompletes() throws {
        let bench = try Bench(options: { LaneReplicaOptions(backupRoot: $0.appendingPathComponent("backup")) })
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)
        let (secret, bytes) = Self.fileEntry("pwned\n")

        let receipt = try bench.reset(
            ["l": Self.linkEntry(bench.outside.path), "l/secret.txt": secret], bytes: [bytes])

        #expect(receipt.completedReset)
        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, "l/secret.txt", .overwrite)
        #expect(bench.replica.state.entries["l/secret.txt"] == nil)
        #expect((FileManager.default.subpaths(atPath: bench.backup!.path) ?? []).isEmpty)
        #expect(!FileManager.default.fileExists(
            atPath: bench.state.appendingPathComponent(LaneReplica.intentName).path))
    }

    /// Missing test 3: a reset that omits `d/x`, written while `d` was a directory and now a link to the outside,
    /// holds the omission and removes nothing. Protects the refusal in `remove` (`if let refusal = tree.refusal(path)`)
    /// for a reset's omissions, which never pass `apply`. Without it `outside/x` is unlinked.
    @Test func aResetOmissionBelowALinkIsHeldNotRemoved() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (op, data) = Self.write("d/x", "lane x\n")
        try bench.send([op], bytes: [data])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createSymbolicLink(atPath: bench.path("d"), withDestinationPath: bench.outside.path)
        try Data("outside x\n".utf8).write(to: bench.outside.appendingPathComponent("x"))
        let before = Self.snapshot(bench.outside)

        let receipt = try bench.reset([:])

        #expect(receipt.completedReset)
        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, "d/x", .resetOmission)
        // The entry keeps its pre-image (`newlyPending` restore in `finishReset`).
        #expect(bench.replica.state.entries["d/x"] != nil)
    }

    // MARK: - Rollback and undo (review S4-5)

    /// Protects `try? tree.removeTree(record.path)` in `LaneReplica.restore` (the rollback's removal, through the
    /// gate). Without it `FileManager.removeItem(at: <tree>/d/x)` follows the link `d` and removes `outside/x`.
    @Test func aRollbackRemovalBelowALinkRemovesNothingOutside() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        #expect(bench.replica.state.checkpoint?.journalSegment != nil)
        let (op, data) = Self.write("d/x", "lane x\n")
        try bench.send([op], bytes: [data])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createSymbolicLink(atPath: bench.path("d"), withDestinationPath: bench.outside.path)
        try Data("outside x\n".utf8).write(to: bench.outside.appendingPathComponent("x"))
        let before = Self.snapshot(bench.outside)

        #expect(bench.replica.rollBack() != nil)

        #expect(Self.snapshot(bench.outside) == before)
        // The link was not pruned as if it were an empty directory either.
        #expect(try fm.destinationOfSymbolicLink(atPath: bench.path("d")) == bench.outside.path)
    }

    /// Missing test 5: the rollback's saved tip is read through the gate. Protects `bytes: { tree.contents(record.path)
    /// }` in `rollBack` (and so `LaneTreeGate.contents`): the old `FileManager.contents(atPath:)` followed the link
    /// `d` and saved `outside/x`'s bytes into the redo journal, which `undo` then writes into the tree.
    @Test func theRollbacksTipIsReadThroughTheGate() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        let (op, data) = Self.write("d/x", "lane x\n")
        try bench.send([op], bytes: [data])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createSymbolicLink(atPath: bench.path("d"), withDestinationPath: bench.outside.path)
        let outsideBytes = Data("outside x\n".utf8)
        try outsideBytes.write(to: bench.outside.appendingPathComponent("x"))

        #expect(bench.replica.rollBack() != nil)

        #expect(!bench.redoFiles().values.contains(outsideBytes))
        #expect(!bench.redoFiles().keys.contains { $0.contains("blob-") })
    }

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

    /// A rollback removing a whole subtree: the honest part goes, and a link met inside it is unlinked as itself.
    /// PINS BEHAVIOUR THAT ALREADY HELD (review S4-1): Foundation's recursive removal never followed an inner link
    /// either, so this would pass before the gate. It guards `fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW)` in
    /// `LaneTreeGate.removeEntry` against a regression to a following `stat`, which would empty the outside directory.
    @Test func aRollbackRemovingASubtreeUnlinksTheLinksInsideItAndNothingBeyond() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d/keep/deeper"), withIntermediateDirectories: true)
        try Data("k\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/keep/deeper/k.txt")))
        try fm.createSymbolicLink(atPath: bench.path("d/out"), withDestinationPath: bench.outside.path)
        try fm.createSymbolicLink(atPath: bench.path("d/keep/out2"), withDestinationPath: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        #expect(bench.replica.rollBack() != nil)

        #expect(Self.snapshot(bench.outside) == before)
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil)
        #expect(bench.replica.state.entries["d"] == nil)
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

    /// Protects the `.symlink` case of `LaneTreeGate.checkParents`, the walk the tests' fault seam takes (any file
    /// system but the live one): without it the seam's by-path `createFile`/`rename` write into the outside directory.
    @Test func throughTheFaultSeamALinkedDirectoryIsRefusedToo() throws {
        let seam = FaultyLaneFileSystem()
        let bench = try Bench(fileSystem: seam)
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("l/secret.txt", "pwned\n")
        try bench.send([op, .delete(path: "l/sub/inner.txt")], bytes: [data])

        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, "l/secret.txt", .overwrite)
        Self.expectRefused(bench, "l/sub/inner.txt", .delete)
        #expect(!seam.opened.contains { $0.hasPrefix(bench.path("l") + "/") })
    }

    // MARK: - Names (review S1-1, S5-4)

    /// Protects `HydrangeaProtectedNames.isGitDirectory($0)` in `LaneTreeGate.components`: the first gate refused
    /// `.git` in any letter case; the original name check refused only `.git` exactly, so `.GIT/hooks/post-checkout`
    /// was written (on a case-insensitive volume, into the repository's `.git`).
    @Test func aGitDirectoryInAnyLetterCaseIsRefusedByName() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (op, data) = Self.write(".GIT/hooks/post-checkout", "#!/bin/sh\n", executable: true)
        let (other, more) = Self.write("sub/.Git/config", "[core]\n")
        try bench.send([op, other], bytes: [data, more])

        #expect((try? FileManager.default.attributesOfItem(atPath: bench.path(".GIT"))) == nil)
        #expect((try? FileManager.default.attributesOfItem(atPath: bench.path("sub"))) == nil)
        Self.expectRefused(bench, ".GIT/hooks/post-checkout", .overwrite)
        Self.expectRefused(bench, "sub/.Git/config", .overwrite)
        #expect(LaneReplica.contained(".GIT/x", in: bench.tree) == nil)
    }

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

    /// h3-lane-fix-1 (found in this round): a `/` followed by a combining mark is one `Character`, so the first gate's
    /// `split(separator: "/")` left `l/\u{301}x` as ONE component and its final `openat(root, "l/\u{301}x", …)` let
    /// the kernel walk `l`, following the link into the outside directory. Protects the byte split in
    /// `LaneTreeGate.components` (`HydrangeaProtectedNames.components`). Fails on the first gate: `outside/\u{301}x`
    /// is written.
    @Test func aSlashMergedWithACombiningMarkIsStillCutThere() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.snapshot(bench.outside)
        let path = "l/\u{301}x"
        #expect(path.split(separator: "/").count == 1)

        let (op, data) = Self.write(path, "pwned\n")
        try bench.send([op], bytes: [data])

        #expect(Self.snapshot(bench.outside) == before)
        Self.expectRefused(bench, path, .overwrite)
    }

    /// Review S5-4: a link whose text holds a NUL (which `symlinkat` would cut short while the entry kept it all) is
    /// held, not made. Protects `target.utf8.contains(0)` in `refusal(of:)` (and the same guard in
    /// `LaneTreeGate.createSymbolicLink`).
    @Test func aLinkTextWithANulIsRefused() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()

        try bench.send([.symlink(path: "n", target: "a\u{0}b")])

        Self.expectRefused(bench, "n", .overwrite)
        #expect((try? FileManager.default.attributesOfItem(atPath: bench.path("n"))) == nil)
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

    /// The other side of the same rule: a SESSION lane carries `.nucleic/...` as before (only a root lane reserves it;
    /// the capture leaves it out of every listing, so an honest owner never sends it). Pins the scope of the line
    /// above (`if case .projectRoot = subject`).
    @Test func aSessionLaneDoesNotReserveDotNucleic() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (op, data) = Self.write(".nucleic/attachments/a.txt", "a\n")

        let receipt = try bench.send([op], bytes: [data])

        #expect(receipt.reconciles.isEmpty && receipt.blocked == nil)
        #expect(bench.replica.state.entries[".nucleic/attachments/a.txt"] != nil)
    }

    // MARK: - The lane's own folder (review S1-2b)

    /// Pure: where the node anchors a lane. Protects `LaneReplica.anchor(for:checkout:nodeRoot:)`.
    @Test func theAnchorIsTheCheckoutTheNodesDirectoryOrTheBase() {
        let node = URL(fileURLWithPath: "/n")
        func anchor(_ tree: String, _ checkout: String?) -> String {
            LaneReplica.anchor(for: URL(fileURLWithPath: tree), checkout: checkout, nodeRoot: node).path
        }
        #expect(anchor("/c/.nucleic/worktrees/.lanes/s", "/c") == "/c")
        #expect(anchor("/c/.nucleic/worktrees/slug", "/c") == "/c")
        #expect(anchor("/c", "/c") == "/c")
        #expect(anchor("/n/lanes/s/tree", "/c") == "/n")
        #expect(anchor("/base/repo/.lanes/s", "/c") == "/base/repo")
        #expect(anchor("/base/repo/slug", nil) == "/base/repo")
        // A sibling whose name starts with the checkout's is not below it.
        #expect(anchor("/cx/.lanes/s", "/c") == "/cx")
    }

    /// Missing test 11: a lane whose folder is reached through a link BELOW its anchor (here the checkout's
    /// `.nucleic/worktrees`, swapped for a link after the lane opened) is refused whole: every apply blocks with a
    /// readable reason, nothing lands at the link's target, the block is retried with each frame (no loop: one
    /// keepalive, one retry), and the lane resumes by itself once the link is gone. Protects the root walk in
    /// `LaneTreeGate.openRoot` (`throw LaneRootRefusal(folder:)`) and `rootBlocked` in `refusal(of:)`. Without them
    /// the write lands in `outside/wt/.lanes/s/x`.
    @Test func aLaneReachedThroughALinkBelowItsAnchorBlocksAndResumes() throws {
        // h3-sdk-fix-4-p1 (review 2, S4-1): `lane:` before `checkout:`, as the init declares them.
        let bench = try Bench(lane: ".nucleic/worktrees/.lanes/s", checkout: "checkout")
        defer { bench.cleanup() }
        let fm = FileManager.default
        // `init` made the lane's folder by the walk from the anchor.
        #expect(fm.fileExists(atPath: bench.tree.path))
        try bench.start()
        let worktrees = bench.root.appendingPathComponent("checkout/.nucleic/worktrees")
        let aside = bench.root.appendingPathComponent("checkout/.nucleic/worktrees-aside")
        try fm.moveItem(at: worktrees, to: aside)
        try fm.createDirectory(
            at: bench.outside.appendingPathComponent("wt/.lanes/s"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: worktrees, withDestinationURL: bench.outside.appendingPathComponent("wt"))
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("x", "x\n")
        let receipt = try bench.send([op], bytes: [data])

        #expect(receipt.blocked?.reason == "the lane's folder is reached through a link: .nucleic/worktrees")
        #expect(bench.replica.cursor?.opSeq == bench.applied - 1)
        #expect(bench.replica.pendingReconciles.isEmpty)
        #expect(Self.snapshot(bench.outside) == before)
        let retried = bench.keepalive()
        #expect(retried.blocked != nil || bench.replica.state.blocked != nil)
        #expect(Self.snapshot(bench.outside) == before)

        try fm.removeItem(at: worktrees)
        try fm.moveItem(at: aside, to: worktrees)
        let resumed = bench.keepalive()

        #expect(resumed.blocked == nil && bench.replica.state.blocked == nil)
        #expect(fm.contents(atPath: bench.path("x")) == data)
        #expect(Self.snapshot(bench.outside) == before)
    }

    /// The case the plan accepts as a loss: the base folder inside the checkout (`.nucleic/worktrees`) is a link when
    /// the lane opens (a user's own link to another disk, or one planted). `init` makes nothing at its target, and the
    /// lane blocks with the readable reason. Protects the creating walk in `LaneTreeGate.createRoot`/`openRoot`
    /// (`mkdirat` only below a no-follow open). Without it the old `createDirectory(withIntermediateDirectories:)`
    /// made `outside/.lanes/s` and every op wrote there.
    @Test func aLinkAtTheBaseFolderInsideTheCheckoutCreatesNothingAtItsTarget() throws {
        let bench = try Bench(lane: ".nucleic/worktrees/.lanes/s", checkout: "checkout") { root in
            let fm = FileManager.default
            try fm.createDirectory(
                at: root.appendingPathComponent("checkout/.nucleic"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(
                at: root.appendingPathComponent("checkout/.nucleic/worktrees"),
                withDestinationURL: root.appendingPathComponent("outside"))
        }
        defer { bench.cleanup() }
        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: bench.outside.appendingPathComponent(".lanes").path))
        try bench.start()
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("x", "x\n")
        let receipt = try bench.send([op], bytes: [data])

        #expect(receipt.blocked?.reason == "the lane's folder is reached through a link: .nucleic/worktrees")
        #expect(Self.snapshot(bench.outside) == before)
    }

    // MARK: - Descriptors (review S4-6)

    /// Missing test 8: many operations (writes six directories deep, renames across trees, deletes, and refusals
    /// through a link) leave no descriptor open. Protects every `close` on the walk's paths (`openRoot`, `openParent`,
    /// `openRegular`, `removeEntry`). h3-sdk-fix-4-p1 (review 2, S4-3): other suites run in parallel in this process
    /// (git children hold pipes), so a small slack could fail without a leak. The rounds are now 400 (1,600 ops, each
    /// opening several descriptors) and the bound 128: a leak of one descriptor per op shows as 1,600, while the
    /// neighbours' churn stays under the bound.
    @Test func manyOperationsLeakNoDescriptors() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        try bench.replicateLinkToOutside()
        let before = Self.openDescriptorCount()

        for round in 0..<400 {
            let (write, bytes) = Self.write("p/q/r/s/t/u/f\(round)", "f\(round)\n")
            let (refused, refusedBytes) = Self.write("l/sub/x\(round)", "x\n")
            try bench.send(
                [write, .rename(from: "p/q/r/s/t/u/f\(round)", to: "v/w/x/y/z/g\(round)"),
                 .delete(path: "v/w/x/y/z/g\(round)"), refused],
                bytes: [bytes, refusedBytes])
        }

        let after = Self.openDescriptorCount()
        #expect(before >= 0 && after >= 0)
        #expect(after - before < 128, "descriptors before \(before), after \(after)")
        #expect(bench.replica.state.blocked == nil)
    }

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

    /// An honest sequence comes out as it did before the gate: nested directories made, a link made and then replaced
    /// by a file, a rename across directories (the destination's directories made, the emptied source directory
    /// pruned), a delete, modes exact, no temp file left, nothing held. PINS BEHAVIOUR THAT ALREADY HELD (review S4-1):
    /// a regression guard for the creating walk's `mkdirat` in `LaneTreeGate.openParent` and the `renameat` between
    /// two parents in `LaneTreeGate.rename`, not a proof of containment.
    @Test func anHonestSequenceGivesTheSameTreeAsBefore() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let (c, cBytes) = Self.write("a/b/c.txt", "c\n", executable: true)
        let (d, dBytes) = Self.write("a/d.txt", "d\n")
        let (file, fileBytes) = Self.write("a/link", "now a file\n")
        let receipts = [
            try bench.send([c, d], bytes: [cBytes, dBytes]),
            try bench.send([.symlink(path: "a/link", target: "b/c.txt")]),
            try bench.send([file], bytes: [fileBytes]),
            try bench.send([.rename(from: "a/b/c.txt", to: "e/f/c.txt"), .delete(path: "a/d.txt")]),
        ]

        #expect(receipts.allSatisfy { $0.blocked == nil && $0.reconciles.isEmpty })
        #expect(bench.replica.cursor?.opSeq == bench.applied)
        #expect(bench.replica.pendingReconciles.isEmpty && bench.replica.state.blocked == nil)
        #expect(bench.replica.state.entries.keys.sorted() == ["a/link", "e/f/c.txt"])
        let tree = Self.snapshot(bench.tree)
        #expect(Set(tree.keys) == ["a", "a/link", "e", "e/f", "e/f/c.txt"])
        #expect(tree["a/link"] == "file \(0o644) \(fileBytes.base64EncodedString())")
        #expect(tree["e/f/c.txt"] == "file \(0o755) \(cBytes.base64EncodedString())")
        #expect(!tree.keys.contains { ($0 as NSString).lastPathComponent.hasPrefix(LaneReplica.temporaryPrefix) })
    }

    // MARK: - h3-sdk-fix-4-p1: reserved names under the follower's folding (review 2, S1-B)

    /// A root lane refuses the configured base in every spelling a default macOS volume takes for it: the Kelvin sign
    /// for `K`, the long s for `s`, another letter case, the decomposed form of a precomposed letter. Protects
    /// `spellsReserved` (`HydrangeaPathBytes.fold`) in `HydrangeaProtectedNames.hasPrefix`, used by
    /// `LaneTreeGate.validated`. Fails before this round: `spells` compared a non-ASCII code point exactly, so all but
    /// `wt/MYKIT/x` were written into the base.
    @Test func aRootLaneRefusesTheReservedBaseInEveryFoldedSpelling() throws {
        let bench = try Bench(
            subject: .projectRoot(projectUUID: UUID(), writerDeviceID: "owner"),
            reserved: [["wt", "MyKit"], ["wt", "boss"], ["wt", "caf\u{E9}"]])
        defer { bench.cleanup() }
        try bench.start()
        let refused = ["wt/My\u{212A}it/x", "wt/MYKIT/x", "wt/bo\u{17F}\u{17F}/x", "wt/cafe\u{301}/x", "wt/CAF\u{C9}/x"]
        var ops: [LaneOp] = []
        var bytes: [Data] = []
        for path in refused {
            let (op, data) = Self.write(path, "x\n")
            ops.append(op)
            bytes.append(data)
        }
        let (allowed, allowedBytes) = Self.write("wt/other/x", "fine\n")
        try bench.send(ops + [allowed], bytes: bytes + [allowedBytes])

        for path in refused {
            Self.expectRefused(bench, path, .overwrite)
            #expect(bench.held(path)?.reason.contains("a root lane never writes there") == true, "\(path)")
        }
        #expect(Set(Self.snapshot(bench.tree).keys) == ["wt", "wt/other", "wt/other/x"])
    }

    /// A proper ancestor of a reserved base (`wt` for `wt/repo`) may be used as a directory, never made a link or a
    /// file, nor moved, nor have something moved onto it. Protects `LaneTreeGate.reservedAncestor` in
    /// `refusal(of:)`. Fails before this round: `symlink("wt", outside)` was made (the review's ancestor route), after
    /// which the node's own operations at `wt/repo/...` followed it.
    @Test func aRootLaneNeverMakesAReservedBasesAncestorALinkOrAFile() throws {
        let bench = try Bench(
            subject: .projectRoot(projectUUID: UUID(), writerDeviceID: "owner"), reserved: [["wt", "repo"]])
        defer { bench.cleanup() }
        try bench.start()
        let (a, aBytes) = Self.write("a", "a\n")
        try bench.send([a], bytes: [aBytes])

        try bench.send([.symlink(path: "WT", target: bench.outside.path)])
        Self.expectRefused(bench, "WT", .overwrite)
        #expect(bench.held("WT")?.reason.contains("never replace or move it") == true)
        let (file, fileBytes) = Self.write("wt", "file\n")
        try bench.send([file], bytes: [fileBytes])
        Self.expectRefused(bench, "wt", .overwrite)
        try bench.send([.rename(from: "a", to: "wt")])
        #expect(bench.held("a")?.operation == .renameSource)
        let (inside, insideBytes) = Self.write("wt/notes/n.txt", "n\n")
        try bench.send([inside], bytes: [insideBytes])

        let tree = Self.snapshot(bench.tree)
        #expect(tree.keys.contains("wt/notes/n.txt"))
        #expect(tree.keys.contains("a"))
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: bench.path("WT"))) == nil)
    }

    /// A root lane refuses `.nucleic` at ANY depth (a nested project's own `.nucleic/worktrees/.lanes/<id>` holds lane
    /// folders of its own); a session lane still carries it. Protects `nucleicAnyDepth` in `LaneTreeGate.validated`.
    /// Fails before this round: only a first component `.nucleic` was reserved.
    @Test func aRootLaneRefusesDotNucleicAtAnyDepth() throws {
        let bench = try Bench(subject: .projectRoot(projectUUID: UUID(), writerDeviceID: "owner"))
        defer { bench.cleanup() }
        try bench.start()
        let (deep, deepBytes) = Self.write("sub/.nucleic/worktrees/x", "x\n")
        try bench.send([deep, .symlink(path: "a/b/.NUCLEIC", target: bench.outside.path)], bytes: [deepBytes])

        Self.expectRefused(bench, "sub/.nucleic/worktrees/x", .overwrite)
        Self.expectRefused(bench, "a/b/.NUCLEIC", .overwrite)
        #expect(Self.snapshot(bench.tree).isEmpty)

        let session = try Bench()
        defer { session.cleanup() }
        try session.start()
        let (nested, nestedBytes) = Self.write("sub/.nucleic/x", "x\n")
        let receipt = try session.send([nested], bytes: [nestedBytes])
        #expect(receipt.reconciles.isEmpty && session.replica.state.entries["sub/.nucleic/x"] != nil)
    }

    // MARK: - h3-sdk-fix-4-p1: the root's relation to its anchor (review 2, S2-D)

    /// A lane folder that is not below the anchor it was given is refused, never opened by its own path: `init` makes
    /// nothing, every apply blocks with the readable reason, nothing is written. Protects the `unanchored` refusal of
    /// `LaneTreeGate.rootWalk` (`openWalk`, `rootRefusal`, `createRoot`). Fails before this round: `rootWalk` fell back
    /// to the root's own path and the write landed.
    @Test func aLaneNotBelowItsAnchorIsRefusedAndNeverOpenedByItsPath() throws {
        let bench = try Bench(anchorPath: "elsewhere")
        defer { bench.cleanup() }
        #expect(!FileManager.default.fileExists(atPath: bench.tree.path))
        let (op, data) = Self.write("x", "x\n")
        _ = try? bench.reset([:], newEpoch: false)
        let receipt = try bench.send([op], bytes: [data])

        #expect((receipt.blocked ?? bench.replica.state.blocked)?.reason.contains("is not below its anchor") == true)
        #expect(!FileManager.default.fileExists(atPath: bench.path("x")))
    }

    /// A checkout spelled through a link (another spelling of the same folder, as `/var` and `/private/var`, or a
    /// symlinked project folder) is still the anchor: the walk below it follows no link, so a link planted at
    /// `.nucleic/worktrees` blocks the lane. Protects the identity branch of `LaneTreeGate.relation`. Fails before this
    /// round: no byte prefix, so `rootWalk` opened the root by path and the write went through the planted link.
    @Test func aCheckoutSpelledThroughALinkIsStillTheAnchor() throws {
        let bench = try Bench(
            lane: "real/checkout/.nucleic/worktrees/.lanes/s", anchorPath: "alias/checkout"
        ) { root in
            let fm = FileManager.default
            try fm.createDirectory(
                at: root.appendingPathComponent("real/checkout"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(
                at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("real"))
        }
        defer { bench.cleanup() }
        let fm = FileManager.default
        try bench.start()
        let worktrees = bench.root.appendingPathComponent("real/checkout/.nucleic/worktrees")
        try fm.moveItem(at: worktrees, to: bench.root.appendingPathComponent("real/checkout/.nucleic/aside"))
        try fm.createDirectory(
            at: bench.outside.appendingPathComponent("wt/.lanes/s"), withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: worktrees, withDestinationURL: bench.outside.appendingPathComponent("wt"))
        let before = Self.snapshot(bench.outside)

        let (op, data) = Self.write("x", "x\n")
        let receipt = try bench.send([op], bytes: [data])

        #expect(receipt.blocked?.reason == "the lane's folder is reached through a link: .nucleic/worktrees")
        #expect(Self.snapshot(bench.outside) == before)
    }

    // MARK: - h3-sdk-fix-4-p1: keys by bytes (review 2, S2-A), names refused since (S3-A)

    /// The lane holds `caf\u{E9}`: a write of `cafe\u{301}` (the same characters in other bytes; two files on ext4) is
    /// held with its reason, never merged into the first entry; a rename from one spelling to the other is not a
    /// collision. Protects `equivalentEntryKey` in `refusal(of:)`. Fails before this round: the write went through and
    /// `entries` kept one key for two names.
    @Test func aNameTheLaneHoldsInOtherBytesIsHeldNotMerged() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let precomposed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        let (first, firstBytes) = Self.write(precomposed, "one\n")
        try bench.send([first], bytes: [firstBytes])
        let (second, secondBytes) = Self.write(decomposed, "two\n")
        try bench.send([second], bytes: [secondBytes])

        let held = try #require(bench.replica.pendingReconciles.first { $0.path.utf8.elementsEqual(decomposed.utf8) })
        #expect(held.reason.contains("the same characters in other bytes"))
        #expect(bench.replica.state.entries.count == 1)
        #expect(bench.replica.state.entries.keys.first?.utf8.elementsEqual(precomposed.utf8) == true)

        try bench.send([.rename(from: precomposed, to: decomposed)])
        #expect(bench.replica.state.entries.keys.first?.utf8.elementsEqual(decomposed.utf8) == true)
    }

    /// Entries an older version took under a name the gate's rule now refuses leave the list once, at open, with the
    /// disk untouched and nothing held (they were held again at every start). Protects the sweep in `LaneReplica.init`.
    /// Fails before this round: the entry stayed, and its delete was held for good.
    @Test func entriesUnderARefusedNameAreDroppedOnceAndTheDiskIsUntouched() throws {
        let entry = LaneEntry(kind: .file, executable: false, size: 4, digest: "d", chunks: [])
        let bench = try Bench(beforeOpening: { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("tree/.GIT"), withIntermediateDirectories: true)
            try Data("cfg\n".utf8).write(to: root.appendingPathComponent("tree/.GIT/config"))
            var saved = LaneReplicaState(subject: Stream.subject)
            saved.epoch = LaneReplicaContainmentTests.epoch
            saved.entries = [".GIT/config": entry, "ok.txt": entry]
            try fm.createDirectory(at: root.appendingPathComponent("state"), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: root.appendingPathComponent("state/lane.json"))
        })
        defer { bench.cleanup() }

        #expect(bench.replica.state.entries[".GIT/config"] == nil)
        #expect(bench.replica.state.entries["ok.txt"] != nil)
        #expect(bench.replica.pendingReconciles.isEmpty)
        #expect(FileManager.default.contents(atPath: bench.path(".GIT/config")) == Data("cfg\n".utf8))
    }

    // MARK: - h3-sdk-fix-4-p1: the backup's folders, and an aborted adoption's `.git`

    /// A backup of a path whose folder name ends with a Prepend code point (`l\u{600}/a/b`) or whose name starts with
    /// a combining mark makes its folders cut at bytes. Protects the byte cut in `LaneBackup.makeParents`. Fails
    /// before this round: the `Character` split kept `l\u{600}/a` as one folder, its single-level `mkdir` failed, and
    /// the backup (so the apply of a protected lane) blocked.
    @Test func aBackupCutsItsFoldersAtBytes() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-backup-bytes-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let tree = root.appendingPathComponent("tree")
        let backups = root.appendingPathComponent("backup")
        for path in ["l\u{600}/a/b", "m/\u{301}n/o"] {
            let file = tree.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("pre\n".utf8).write(to: file)
            let record = try LaneBackup.preserve(path: path, from: tree, into: backups, opSeq: 1)
            let copy = backups.appendingPathComponent(record.directory).appendingPathComponent(path)
            #expect(fm.contents(atPath: copy.path) == Data("pre\n".utf8), "\(path.debugDescription)")
        }
    }

    /// An adoption aborted after the lanes folder was swapped for a link to a victim holding a repository at the
    /// lane's name: the move back is refused and the detach removes nothing through the link (the victim's `.git`
    /// stays). Protects the walk in `HydrangeaLaneAdoption.detach` and `LaneWorktree.move`. Fails before this round:
    /// `removeItem(at: <lane>/.git)` deleted the victim's repository.
    @Test func anAbortedAdoptionRemovesNoGitEntryThroughALinkedLanesFolder() async throws {
        let base = try await Stream.pair()
        defer { base.repo.cleanup() }
        let fm = FileManager.default
        let container = URL(fileURLWithPath: base.repo.container)
        let laneRoot = container.appendingPathComponent("lanebase/.lanes/s")
        let replica = LaneReplica(
            subject: Stream.subject, treeRoot: laneRoot, stateRoot: container.appendingPathComponent("lane-state"),
            cache: LaneChunkCache(directory: container.appendingPathComponent("lane-chunks")))
        var pair = Stream.Pair(repo: base.repo, publisher: base.publisher, replica: replica, laneRoot: laneRoot)
        Stream.pump(
            pair.publisher.attach(peer: "standby", request: Stream.request(cursor: nil), now: Stream.at), &pair)
        let destination = container.appendingPathComponent("worktrees/s")
        let adoption = HydrangeaLaneAdoption()
        let adopted = try await adoption.adopt(HydrangeaLaneAdoption.Request(
            replica: pair.replica, repoPath: base.repo.root, destination: destination, branch: "nucleic/s",
            ownerDeviceID: "owner", rollBackToCheckpoint: false, worktreeName: "s"))

        let lanes = container.appendingPathComponent("lanebase/.lanes")
        let victim = container.appendingPathComponent("victim")
        try fm.moveItem(at: lanes, to: container.appendingPathComponent("lanes-moved"))
        try fm.createDirectory(at: victim.appendingPathComponent("s/.git"), withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: victim.appendingPathComponent("s/.git/HEAD"))
        try fm.createSymbolicLink(at: lanes, withDestinationURL: victim)

        await adoption.abort(adopted, replica: pair.replica, repoPath: base.repo.root)

        #expect(fm.contents(atPath: victim.appendingPathComponent("s/.git/HEAD").path) != nil)
    }

    // MARK: - h3-sdk-fix-5-q1: the anchor's identity search stays above the lane (review sdk-2, B-1, S4)

    /// A lanes base OUTSIDE the checkout, and a link planted AT the lane's own folder (`<base>/.lanes/s -> <checkout>`)
    /// or at another lane's (`<base>/.lanes/n -> <node>`): neither the checkout nor the node's directory becomes the
    /// lane's anchor (the base stays it, and the folder is refused as reached through a link), and a replica given the
    /// checkout as its anchor is refused as not below it: nothing is written into the checkout. Protects the bound of
    /// the identity search in `LaneTreeGate.relation` (`identityWithin`, `laneBase`) as `LaneReplica.anchor(for:…)`,
    /// `LaneTreeGate.rootWalk` and `LaneFolder` use it. Fails on the code before this round: the search `stat`ed every
    /// prefix of the lane's path, links followed, so `<base>/.lanes/s` matched the checkout: `anchor(for:)` returned the
    /// checkout, the folder had no refusal, and the write landed at `<checkout>/x`.
    @Test func aLinkAtALaneFolderBelowAnOutsideBaseNeverMakesTheCheckoutItsAnchor() throws {
        let bench = try Bench(lane: "base/.lanes/s", anchorPath: "checkout") { root in
            let fm = FileManager.default
            try fm.createDirectory(
                at: root.appendingPathComponent("checkout"), withIntermediateDirectories: true)
            try Data("keep\n".utf8).write(to: root.appendingPathComponent("checkout/keep.txt"))
            try fm.createDirectory(at: root.appendingPathComponent("node"), withIntermediateDirectories: true)
            try fm.createDirectory(
                at: root.appendingPathComponent("base/.lanes"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(
                at: root.appendingPathComponent("base/.lanes/s"),
                withDestinationURL: root.appendingPathComponent("checkout"))
            try fm.createSymbolicLink(
                at: root.appendingPathComponent("base/.lanes/n"),
                withDestinationURL: root.appendingPathComponent("node"))
        }
        defer { bench.cleanup() }
        let checkout = bench.root.appendingPathComponent("checkout")
        let node = bench.root.appendingPathComponent("node")
        let base = bench.root.appendingPathComponent("base").path
        let before = Self.snapshot(checkout)

        // Where the node anchors such a lane: the base, never what the link points at.
        #expect(LaneReplica.anchor(for: bench.tree, checkout: checkout.path, nodeRoot: node).path == base)
        let other = bench.root.appendingPathComponent("base/.lanes/n")
        #expect(LaneReplica.anchor(for: other, checkout: checkout.path, nodeRoot: node).path == base)
        // The node's own folder operations meet the link (the same walk).
        let folder = LaneFolder(root: bench.tree, checkout: checkout.path, nodeRoot: node)
        #expect(folder.refusal == "the lane's folder is reached through a link: .lanes/s")

        // A replica given the checkout as its anchor is refused, never written through.
        let (op, data) = Self.write("x", "x\n")
        _ = try? bench.reset([:], newEpoch: false)
        let receipt = try bench.send([op], bytes: [data])
        #expect((receipt.blocked ?? bench.replica.state.blocked)?.reason.contains("is not below its anchor") == true)
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("x").path))
        #expect(Self.snapshot(checkout) == before)
    }

    // MARK: - h3-sdk-fix-5-q1: the key guard on what frees a name (review sdk-2, B-3, S4)

    /// The lane holds `caf\u{E9}` (precomposed): a delete of `cafe\u{301}` (decomposed: the same characters in other
    /// bytes) and a rename FROM it are held with the reason, the lane's own file and entry untouched. Protects
    /// `freeing` in `LaneReplica.refusal(of:)` for `.delete` and a rename's source. Fails on the code before this
    /// round: the delete went through, `entries["cafe\u{301}"] = nil` dropped the precomposed entry (and on APFS the
    /// unlink removed the lane's own file), and the rename moved the wrong file under the held entry's digest.
    @Test func aDeleteOrARenameFromANameTheLaneHoldsInOtherBytesIsHeld() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        try bench.start()
        let precomposed = "caf\u{E9}"
        let decomposed = "cafe\u{301}"
        let (first, firstBytes) = Self.write(precomposed, "one\n")
        try bench.send([first], bytes: [firstBytes])
        func heldBytes(_ path: String) -> PendingReconcile? {
            bench.replica.pendingReconciles.first { $0.path.utf8.elementsEqual(path.utf8) }
        }
        func holdsOnlyThePrecomposedEntry() -> Bool {
            bench.replica.state.entries.count == 1
                && bench.replica.state.entries.keys.first?.utf8.elementsEqual(precomposed.utf8) == true
        }

        try bench.send([.delete(path: decomposed)])
        let deleteHeld = try #require(heldBytes(decomposed))
        #expect(deleteHeld.operation == .delete)
        #expect(deleteHeld.reason.contains("the same characters in other bytes"))
        #expect(holdsOnlyThePrecomposedEntry())
        #expect(FileManager.default.contents(atPath: bench.path(precomposed)) == firstBytes)

        try bench.send([.rename(from: decomposed, to: "x")])
        #expect(bench.replica.pendingReconciles.contains {
            $0.path.utf8.elementsEqual(decomposed.utf8) && $0.operation == .renameSource
                && $0.reason.contains("the same characters in other bytes")
        })
        #expect(holdsOnlyThePrecomposedEntry())
        #expect(!FileManager.default.fileExists(atPath: bench.path("x")))
        #expect(FileManager.default.contents(atPath: bench.path(precomposed)) == firstBytes)
        #expect(bench.replica.state.blocked == nil)
    }

    // MARK: - h3-sdk-fix-6-r1: the seed's held root (review sdk-3, F-6 and its cost)

    /// A lane folder's tree held open for a seed (`LaneFolder.heldTree()`, what the node's seed reads through) reads the
    /// folder its walk reached when it was opened, whatever the folder's PATH names later. The folder renamed away and
    /// ANOTHER REAL folder (no link anywhere: the walk would pass it) put at its path: the reads still give the lane's own
    /// `d/own.txt` and nothing of the other folder, while the path's identity differs from the held one (the node's seed
    /// then discards); put back, the identities are equal again. Protects `LaneHeldTree` (every read relative to the
    /// held root's descriptor) and `LaneFolder.heldTree`. Fails on the code before this round: no held root existed (new
    /// API); by behaviour, the seed read through `folder.files`, a fresh walk from the anchor on every call, which
    /// reached the OTHER folder at the path: its `d/own.txt` ("other") and its `d/secret.txt` entered the capture, and a
    /// swap put back before the closing identity check left them in the baseline (review sdk-3, F-6).
    @Test func aHeldTreeReadsTheFolderItHoldsWhateverItsPathNamesLater() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-held-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let base = root.appendingPathComponent("base")
        let lane = base.appendingPathComponent(".lanes/s")
        let aside = base.appendingPathComponent(".lanes/aside")
        let other = root.appendingPathComponent("other")
        try fm.createDirectory(at: lane.appendingPathComponent("d"), withIntermediateDirectories: true)
        try fm.createDirectory(at: other.appendingPathComponent("d"), withIntermediateDirectories: true)
        try Data("own\n".utf8).write(to: lane.appendingPathComponent("d/own.txt"))
        try Data("other\n".utf8).write(to: other.appendingPathComponent("d/own.txt"))
        try Data("secret\n".utf8).write(to: other.appendingPathComponent("d/secret.txt"))
        let folder = LaneFolder(root: lane, anchor: base)
        let held = try #require(folder.heldTree())
        defer { held.close() }
        #expect(folder.identity() == held.identity)

        try fm.moveItem(at: lane, to: aside)
        try fm.moveItem(at: other, to: lane)
        #expect(folder.identity() != held.identity, "the path names another folder now")
        var capturer = LaneCapturer(root: lane.path, key: Stream.key, fileSystem: held)
        let outcome = capturer.seed(LaneListing(
            paths: ["d/own.txt", "d/secret.txt"], base: nil, scope: nil, completeness: .notRepository))
        #expect(outcome == .seeded(partial: []))
        #expect(capturer.entries["d/own.txt"]?.digest == HydrangeaLaneKey.digest(Data("own\n".utf8)))
        #expect(capturer.entries["d/secret.txt"] == nil)

        try fm.moveItem(at: lane, to: other)
        try fm.moveItem(at: aside, to: lane)
        #expect(folder.identity() == held.identity)
    }

    /// A seed of 2,560 files in 72 nested folders (`d<k>/e<j>/f<i>.txt`) through a held tree opens each folder once:
    /// the DEBUG counter of directory opens below the root equals the number of folders. Every file is seeded with its
    /// own digest; once closed, every call fails `EBADF`. Protects the chain of `LaneHeldTree.withDirectory` (no open for
    /// a folder in the chain or above its end; the chain cut below the shared part on a change of folder) and `close`.
    /// Fails on the code before this round: no held tree or counter (new API); by behaviour the seed took a fresh walk
    /// from the anchor for every `lstat` and open (the review counted ~30 opens per file at this depth: some 75,000
    /// directory opens here instead of 72).
    @Test func aSeedThroughAHeldTreeOpensEachFolderOnce() throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-held-cost-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let base = root.appendingPathComponent("base")
        let lane = base.appendingPathComponent(".lanes/s")
        var files: [String] = []
        for outer in 0..<8 {
            for inner in 0..<8 {
                let folder = "d\(outer)/e\(inner)"
                try fm.createDirectory(at: lane.appendingPathComponent(folder), withIntermediateDirectories: true)
                for index in 0..<40 {
                    let name = "\(folder)/f\(index < 10 ? "0" : "")\(index).txt"
                    try Data("\(name)\n".utf8).write(to: lane.appendingPathComponent(name))
                    files.append(name)
                }
            }
        }
        let folders = 8 + 8 * 8
        let held = try #require(LaneFolder(root: lane, anchor: base).heldTree())
        defer { held.close() }

        var capturer = LaneCapturer(root: lane.path, key: Stream.key, fileSystem: held)
        let outcome = capturer.seed(LaneListing(
            paths: Set(files), base: nil, scope: nil, completeness: .notRepository))
        #expect(outcome == .seeded(partial: []))
        #expect(capturer.entries.count == files.count)
        let sample = "d3/e5/f17.txt"
        #expect(capturer.entries[sample]?.digest == HydrangeaLaneKey.digest(Data("\(sample)\n".utf8)))
        #if DEBUG
        let opens = try #require(held.directoryOpens)
        #expect(opens == folders, "\(opens) directory opens for \(folders) folders")
        #endif

        held.close()
        let path = lane.appendingPathComponent(sample).path
        #expect(throws: LaneFileError(code: EBADF, operation: "lstat", path: path)) { try held.lstat(path) }
    }

    // MARK: - h3-sdk-fix-6-r1: the key guard folds letter case (review sdk-3, F-7)

    /// The lane holds `x/f`: a delete of `X/f` and a write of `X/f` are held with the reason, the lane's own file and
    /// entry untouched; a rename of the lane's own `x/f` onto `x/F` (its own name in another letter case) is no collision.
    /// On every platform (on a case-sensitive one the delete would have touched nothing and the write made a second
    /// file: the price of a guard that cannot know what the volume folds). Protects the fold in
    /// `LaneReplica.equivalentEntryKey` (`HydrangeaPathBytes.foldKey`) and the index `apply` keeps patched. Fails on the
    /// code before this round: `String` keys never met in another letter case, so the delete was applied (on APFS it
    /// unlinked the lane's own `x/f`; on ext4 it dropped nothing and held nothing) and `#require` of the hold fails.
    ///
    /// h3-sdk-int-4 (assigned correction one; class T): the rule "on every platform" is withdrawn: the guard folds
    /// letter case only where the root's volume does. This test now states the rule for a FOLDING volume on every
    /// platform (the answer forced through the init's seam); the volume's own answer and a case-sensitive volume are
    /// `theKeyGuardFoldsLetterCaseExactlyWhereTheVolumeDoes` and `aCaseSensitiveVolumeTakesNamesThatDifferOnlyInCase`.
    @Test func aDeleteOrAWriteOfANameTheLaneHoldsInAnotherLetterCaseIsHeld() throws {
        // h3-sdk-fix-8 (S7-9): the forced answer is a DEBUG-build seam; a release test build skips the body.
        #if DEBUG
        let bench = try Bench(volumeFoldsCase: true)
        defer { bench.cleanup() }
        #expect(bench.replica.volumeFoldsCase)
        try bench.start()
        let (first, firstBytes) = Self.write("x/f", "one\n")
        try bench.send([first], bytes: [firstBytes])
        func held(_ path: String, _ operation: PendingReconcile.Operation) -> PendingReconcile? {
            bench.replica.pendingReconciles.first { $0.path.utf8.elementsEqual(path.utf8) && $0.operation == operation }
        }

        try bench.send([.delete(path: "X/f")])
        let deleteHeld = try #require(held("X/f", .delete))
        #expect(deleteHeld.reason.contains("another letter case"))
        #expect(bench.replica.state.entries.keys.sorted() == ["x/f"])
        #expect(FileManager.default.contents(atPath: bench.path("x/f")) == firstBytes)

        let (second, secondBytes) = Self.write("X/f", "two\n")
        try bench.send([second], bytes: [secondBytes])
        #expect(held("X/f", .overwrite) != nil)
        #expect(bench.replica.state.entries.keys.sorted() == ["x/f"])
        #expect(FileManager.default.contents(atPath: bench.path("x/f")) == firstBytes)
        #expect(bench.replica.state.blocked == nil)

        try bench.send([.rename(from: "x/f", to: "x/F")])
        #expect(bench.replica.state.entries.keys.sorted() == ["x/F"])
        #expect(bench.replica.state.blocked == nil)
        #endif
    }

    // MARK: - h3-sdk-int-4: the key guard folds letter case only where the volume does (assigned correction one)

    /// Whether the volume holding `directory` takes `Name` for `name`, by the disk itself: a file made under one
    /// spelling, looked up under the other (independent of the replica's probe).
    static func diskFoldsCase(in directory: URL) throws -> Bool {
        let probe = directory.appendingPathComponent("case-probe-\(UUID().uuidString.lowercased())")
        try Data("p".utf8).write(to: probe)
        defer { try? FileManager.default.removeItem(at: probe) }
        let other = directory.appendingPathComponent(probe.lastPathComponent.uppercased())
        var info = stat()
        return lstat(other.path, &info) == 0
    }

    #if canImport(Darwin)
    /// h3-sdk-int-4 (the supervisor's Q3): on Darwin the volume is asked with `fpathconf(_PC_CASE_SENSITIVE)` (1:
    /// case-sensitive, anything else: folds), never with Linux's inode-flags request, which Darwin does not answer (an
    /// error there reads "case-sensitive", so a "unified" probe would take this Mac's folding volume for a case-sensitive
    /// one and the review's F-7 harm would return). Protects the Darwin branch of `LaneTreeGate.foldsLetterCase`; the
    /// Linux branch is shown by the Linux re-run.
    @Test func onDarwinTheVolumeIsAskedWithFpathconf() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        let descriptor = open(bench.tree.path, O_RDONLY | O_DIRECTORY)
        try #require(descriptor >= 0)
        defer { _ = Darwin.close(descriptor) }
        let answer = fpathconf(descriptor, _PC_CASE_SENSITIVE)
        #expect(answer == 0 || answer == 1, "fpathconf answered \(answer)")
        #expect(bench.replica.volumeFoldsCase == (answer != 1))
    }
    #endif

    /// The replica asks the root's volume ONCE when it opens (`LaneReplica.volumeFoldsCase`, through the root's
    /// descriptor) and its answer is what the disk does. On a folding volume (this Mac's default APFS) the review's
    /// case is held: the lane holds `x/f`, a delete and a write of `X/f` are held with the letter-case reason, the
    /// lane's own file untouched. On a case-sensitive one (ext4) neither is a collision: the delete names no entry and
    /// touches nothing, the write makes a second entry and a second file. Protects `LaneTreeGate.rootFoldsLetterCase`
    /// and `LaneReplica.entryKey`. Fails without the probe (an answer fixed either way fails on one of the two kinds
    /// of volume: the first `#expect`).
    ///
    /// h3-sdk-fix-7 (item 1, H3-D151; class T): the equality is now proved where the answer is the volume's own, and
    /// the rule elsewhere is "never case-sensitive where the disk folds". Darwin asks `fpathconf`, whose answer is the
    /// disk's (the replica equals the disk). Linux reads "folds" for every volume not KNOWN case-sensitive by its type,
    /// so a case-sensitive volume of unknown type (a FUSE or network mount that keeps names apart) also answers
    /// "folds": the conservative side, where the guard holds names the disk could have taken. So on every platform the
    /// replica never answers "case-sensitive" where the disk folds (the harm: a delete of `X/f` removing the lane's own
    /// `x/f`), and the hold expectations below follow the REPLICA's answer (their assertions are unchanged). On a
    /// known case-sensitive Linux volume (ext4, tmpfs, overlay) the replica says "case-sensitive" and the second branch
    /// runs, as before; `onLinuxTheLaneRootsVolumeTypeIsRead` pins that. Fails with the Linux answer reverted to
    /// "case-sensitive unless the flag" on a folding volume without the flag (the FUSE share): the first `#expect`.
    @Test func theKeyGuardFoldsLetterCaseExactlyWhereTheVolumeDoes() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        let diskFolds = try Self.diskFoldsCase(in: bench.tree)
        let folds = bench.replica.volumeFoldsCase
        #expect(folds || !diskFolds, "never case-sensitive where the disk folds")
        #if canImport(Darwin)
        #expect(folds == diskFolds)
        #endif
        try bench.start()
        let (first, firstBytes) = Self.write("x/f", "one\n")
        try bench.send([first], bytes: [firstBytes])
        func held(_ path: String, _ operation: PendingReconcile.Operation) -> PendingReconcile? {
            bench.replica.pendingReconciles.first { $0.path.utf8.elementsEqual(path.utf8) && $0.operation == operation }
        }
        func heldForCase() -> Bool {
            bench.replica.pendingReconciles.contains { $0.reason.contains("another letter case") }
        }
        // Each op checked before the next: a later hold of the same path replaces the earlier pending record.
        try bench.send([.delete(path: "X/f")])
        #expect(FileManager.default.contents(atPath: bench.path("x/f")) == firstBytes)
        if folds {
            #expect(held("X/f", .delete)?.reason.contains("another letter case") == true)
            #expect(bench.replica.state.entries.keys.sorted() == ["x/f"])
        } else {
            #expect(!heldForCase())
        }
        let (second, secondBytes) = Self.write("X/f", "two\n")
        try bench.send([second], bytes: [secondBytes])
        #expect(FileManager.default.contents(atPath: bench.path("x/f")) == firstBytes)
        #expect(bench.replica.state.blocked == nil)
        if folds {
            #expect(held("X/f", .overwrite)?.reason.contains("another letter case") == true)
            #expect(bench.replica.state.entries.keys.sorted() == ["x/f"])
        } else {
            #expect(!heldForCase())
            #expect(bench.replica.state.entries.keys.sorted() == ["X/f", "x/f"])
            #expect(FileManager.default.contents(atPath: bench.path("X/f")) == secondBytes)
        }
    }

    /// With the replica's answer forced to "case-sensitive" (the init's seam), `Makefile` and `makefile` are two
    /// names for the key guard: neither is held as a collision, both are entries. Where the disk keeps them apart
    /// (ext4, a case-sensitive APFS) both are applied, two files with their own bytes. On a folding disk (this Mac's
    /// default volume) the disk holds ONE entry for both, so no file content is asserted there: that is exactly why the
    /// replica never takes such a volume for case-sensitive (the probe, `theKeyGuardFoldsLetterCaseExactlyWhereTheVolumeDoes`).
    /// The normal-form guard still holds with case-sensitivity forced: a write of `cafe\u{301}` while the lane holds
    /// `caf\u{E9}` is held. Protects `LaneReplica.entryKey`'s case-sensitive branch (`HydrangeaPathBytes.canonicalKey`).
    /// Fails with the fold forced on every volume (h3-sdk-fix-6-r1's rule): the write of `makefile` is held "in another
    /// letter case".
    @Test func aCaseSensitiveVolumeTakesNamesThatDifferOnlyInCase() throws {
        // h3-sdk-fix-8 (S7-9): the forced answer is a DEBUG-build seam; a release test build skips the body.
        #if DEBUG
        let bench = try Bench(volumeFoldsCase: false)
        defer { bench.cleanup() }
        #expect(!bench.replica.volumeFoldsCase)
        let folds = try Self.diskFoldsCase(in: bench.tree)
        try bench.start()
        let (upper, upperBytes) = Self.write("Makefile", "upper\n")
        let (lower, lowerBytes) = Self.write("makefile", "lower\n")
        try bench.send([upper], bytes: [upperBytes])
        try bench.send([lower], bytes: [lowerBytes])
        #expect(!bench.replica.pendingReconciles.contains { $0.reason.contains("another letter case") })
        #expect(bench.replica.state.blocked == nil)
        #expect(bench.replica.state.entries.keys.sorted() == ["Makefile", "makefile"])
        if !folds {
            #expect(FileManager.default.contents(atPath: bench.path("Makefile")) == upperBytes)
            #expect(FileManager.default.contents(atPath: bench.path("makefile")) == lowerBytes)
        }

        let (composed, composedBytes) = Self.write("caf\u{E9}", "composed\n")
        try bench.send([composed], bytes: [composedBytes])
        let (decomposed, decomposedBytes) = Self.write("cafe\u{301}", "decomposed\n")
        try bench.send([decomposed], bytes: [decomposedBytes])
        let normalForm = bench.replica.pendingReconciles.first {
            $0.path.utf8.elementsEqual("cafe\u{301}".utf8) && $0.operation == .overwrite
        }
        #expect(normalForm?.reason.contains("the same characters in other bytes") == true)
        #endif
    }

    // MARK: - h3-sdk-fix-7: the Linux case answer takes only known types for case-sensitive (item 1, H3-D151)

    /// h3-sdk-fix-7 (item 1, H3-D151): the Linux rule as a pure function, so it runs on every platform. A known
    /// case-sensitive type (the table, pinned here number by number) answers with the per-directory flag (flag set:
    /// folds); every other type reads "folds" whatever the flag says: FUSE and virtiofs (a macOS folder shared into a
    /// Linux guest folds and has no flag: the case pass 2 showed wrong), NFS, SMB2, CIFS, vfat, exfat, ntfs3, 9p, ZFS
    /// (a dataset may be case-insensitive), bcachefs, a made-up value, zero, and no answer at all (`nil`: `fstatfs`
    /// failed or was not found). The count pins that an addition to the table is deliberate. Protects
    /// `LaneVolumeCase.linuxFolds` and `caseSensitiveLinuxTypes`. Fails with `linuxFolds` reverted to
    /// `return caseFoldFlag` (the answer before this round: the `guard` line of `linuxFolds`'s body in `LaneReplica.swift`
    /// deleted): every unknown-type row with the flag false answers "case-sensitive". Fails too with ZFS added to the
    /// table (the count and the ZFS row).
    @Test func theLinuxCaseAnswerTakesOnlyKnownTypesForCaseSensitive() {
        let table = LaneVolumeCase.caseSensitiveLinuxTypes
        #expect(table.count == 7, "a type added to or removed from the table must be deliberate")
        let expected: [UInt32] = [
            0xEF53,  // ext2, ext3, ext4
            0x5846_5342,  // xfs
            0x9123_683E,  // btrfs
            0x0102_1994,  // tmpfs
            0x8584_58F6,  // ramfs
            0x794C_7630,  // overlayfs
            0xF2F5_2010,  // f2fs
        ]
        #expect(table.keys.sorted() == expected.sorted())
        for (type, name) in table {
            let label = "\(name) (0x\(String(type, radix: 16)))"
            #expect(!LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: false), "\(label), no flag: keeps case")
            #expect(LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: true), "\(label), flag set: folds")
        }

        let unknown: [(String, UInt32?)] = [
            ("FUSE and virtiofs", 0x6573_5546), ("NFS", 0x6969), ("SMB2", 0xFE53_4D42), ("CIFS", 0xFF53_4D42),
            ("vfat and msdos", 0x4D44), ("exfat", 0x2011_BAB0), ("ntfs3", 0x7366_746E), ("9p", 0x0102_1997),
            ("ZFS", 0x2FC1_2FC1), ("bcachefs", 0xCA45_1A4E), ("a made-up type", 0xDEAD_BEEF), ("zero", 0),
            ("no answer", nil),
        ]
        for (name, type) in unknown {
            #expect(LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: false), "\(name), no flag: folds")
            #expect(LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: true), "\(name), flag set: folds")
        }
        for (_, type) in unknown {
            if let type { #expect(table[type] == nil, "an unknown type must not be in the table") }
        }
    }

    #if canImport(Glibc)
    /// h3-sdk-fix-7 (item 1, H3-D151): on Linux the lane root's volume type is read through the root's own descriptor
    /// (`fstatfs` found by `dlsym`) and the replica's answer is the rule applied to that type and to the per-directory
    /// flag read with the product's own request. Whatever volume the suite runs on (ext4, tmpfs, overlay: case-sensitive
    /// by type, so "case-sensitive" unless flagged; the FUSE share of a macOS folder: folds), the type is read (not
    /// nil), the replica agrees with the rule, and it is never case-sensitive where the disk folds. Pins
    /// `LaneVolumeCase.fileSystemType` and `LaneTreeGate.foldsLetterCase`'s Linux branch. Fails with the type never read
    /// (`fileSystemType` returning nil: the first `#expect`), and with the old answer (the flag alone) on a folding
    /// volume without the flag: the last `#expect`.
    @Test func onLinuxTheLaneRootsVolumeTypeIsRead() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        let descriptor = open(bench.tree.path, O_RDONLY | O_DIRECTORY)
        try #require(descriptor >= 0)
        defer { _ = close(descriptor) }
        let type = LaneVolumeCase.fileSystemType(descriptor)
        #expect(type != nil, "fstatfs of the lane root answered nothing")
        let flagged: Bool
        #if arch(x86_64) || arch(arm64)
        var flags = 0
        let got = withUnsafeMutablePointer(to: &flags) {
            ioctl(descriptor, 0x8008_6601 as UInt, UnsafeMutableRawPointer($0))
        }
        flagged = got == 0 && flags & 0x4000_0000 != 0
        #else
        flagged = false
        #endif
        let diskFolds = try Self.diskFoldsCase(in: bench.tree)
        #expect(
            bench.replica.volumeFoldsCase == LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: flagged),
            "type \(type.map { "0x" + String($0, radix: 16) } ?? "nil"), flag \(flagged)")
        #expect(bench.replica.volumeFoldsCase || !diskFolds, "never case-sensitive where the disk folds")
    }
    #endif

    // MARK: - h3-sdk-fix-6-r1: a tree that is the checkout through the user's own link (review sdk-3, F-8)

    /// A lease's tree spelled through the user's own link (`<root>/home/proj -> <root>/code/proj`, the checkout): the
    /// node anchors it at the checkout with nothing to walk, its folder has no refusal, and a write lands in the checkout.
    /// Protects `LaneTreeGate.isUsersSpelling` in `LaneReplica.anchor(for:…)` and `LaneTreeGate.rootWalk`. Fails on the
    /// code before this round: `anchor(for:)` gave `<root>/home` (the identity search stopped at the tree's parent), the
    /// folder was refused at the link `proj`, and the replica given the checkout was "not below its anchor": the write
    /// was blocked.
    @Test func aTreeThatIsTheCheckoutThroughTheUsersOwnLinkIsAnchoredAtTheCheckout() throws {
        let bench = try Bench(lane: "home/proj", anchorPath: "code/proj") { root in
            let fm = FileManager.default
            try fm.createDirectory(at: root.appendingPathComponent("code/proj"), withIntermediateDirectories: true)
            try fm.createDirectory(at: root.appendingPathComponent("home"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(
                at: root.appendingPathComponent("home/proj"), withDestinationURL: root.appendingPathComponent("code/proj"))
        }
        defer { bench.cleanup() }
        let checkout = bench.root.appendingPathComponent("code/proj")
        let node = bench.root.appendingPathComponent("node")

        let anchor = LaneReplica.anchor(for: bench.tree, checkout: checkout.path, nodeRoot: node)
        #expect(anchor.standardizedFileURL.path == checkout.standardizedFileURL.path)
        #expect(LaneFolder(root: bench.tree, checkout: checkout.path, nodeRoot: node).refusal == nil)

        try bench.start()
        let (op, data) = Self.write("x", "x\n")
        let receipt = try bench.send([op], bytes: [data])
        #expect(receipt.blocked == nil && bench.replica.state.blocked == nil)
        #expect(FileManager.default.contents(atPath: checkout.appendingPathComponent("x").path) == data)
    }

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

    /// A rollback removes a tree deeper than the walk's old bound (256 levels, one descriptor each, `ELOOP` at 257 and
    /// the error dropped: the path was recorded as restored with the tree still on the disk), completely, with a bounded
    /// number of descriptors (at most 18 at any moment in a DEBUG build, where the walk reports them), unlinks every link
    /// in it as itself, and touches nothing outside. The tree is built in the bench's own temp folder and gone after the
    /// product's walk. Fails with `maxHeldRemovalLevels` made `Int.max` (the peak is 600 and more), and with the old walk
    /// (`ELOOP`: `d` stays on the disk and `restored` named it).
    @Test func aRollbackRemovesATreeDeeperThanTheOldBoundWithFewDescriptors() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        try Self.makeChain(under: bench.path("d"), name: "x", depth: 600, link: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        #if DEBUG
        let probe = LaneRemovalPeak()
        let outcome = LaneRemovalProbe.$peak.withValue(probe) { bench.replica.rollBack() }
        #expect(probe.peak <= 18, "\(probe.peak) descriptors held at once")
        #expect(probe.peak >= 10, "the probe saw \(probe.peak): the walk was not counted")
        #else
        let outcome = bench.replica.rollBack()
        #endif
        let rollback = try #require(outcome)

        #expect(rollback.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "the deep tree is still there")
        #expect(bench.replica.state.entries["d"] == nil)
        #expect(bench.replica.state.partialPaths.isEmpty)
        #expect(Self.snapshot(bench.outside) == before)
    }

    /// Several deep branches and wide folders in one tree (so directories are moved up to the top more than once, and
    /// the top is listed again): all of it goes, nothing is left behind, nothing outside is touched.
    @Test func aTreeWithSeveralDeepBranchesIsRemovedWhole() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        for name in ["a", "b", "c"] {
            try fm.createDirectory(atPath: bench.path("d/\(name)"), withIntermediateDirectories: false)
            try Self.makeChain(under: bench.path("d/\(name)"), name: name, depth: 45, link: bench.outside.path)
            for index in 0..<20 {
                try Data("f\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/\(name)/f\(index).txt")))
            }
        }
        try Data("top\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/top.txt")))
        let before = Self.snapshot(bench.outside)

        let rollback = try #require(bench.replica.rollBack())

        #expect(rollback.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "something of the tree is still there")
        #expect(Self.snapshot(bench.outside) == before)
    }

    /// An entry the walk cannot remove (a folder with no write permission holding a file): everything else of the tree
    /// is removed, the outcome says so (the path is not in `restored`, it is held as partial, and its entry stays as it
    /// was: it is NOT recorded as restored), and a later rollback, once the folder can be written, removes the rest.
    /// Not as root, which can remove what a mode forbids. Fails with the per-entry continuation removed (the first failure
    /// returned at once: the siblings after it stay) and with `restore` recording the path whatever the removal said
    /// (`restored` names `d` and `partialPaths` is empty).
    /// h3-sdk-fix-9 (class T): the locked folders are 0300 (no read bit: the walk cannot open them), no longer 0500.
    /// This round's walk makes a folder it CAN open owner-writable before emptying it (the honest-use loss of review
    /// sdk-5: a read-only module cache), so a 0500 folder is now removed (`aReadOnlyFolderInARolledBackPathIsRemoved`);
    /// a folder the walk cannot open is the case that still cannot be removed. Every expectation is as before (the
    /// search bit is kept, so `stuck.txt` is still seen from outside).
    @Test(.enabled(if: geteuid() != 0, "root removes what a mode forbids"))
    func aRollbackThatLeftSomethingIsNotRecordedAsRestored() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        for folder in ["a/deeper", "locked", "m/n/o", "z", "q/inner/locked"] {
            try fm.createDirectory(atPath: bench.path("d/\(folder)"), withIntermediateDirectories: true)
        }
        for file in ["a/deeper/1.txt", "locked/stuck.txt", "m/n/o/2.txt", "z/3.txt", "first.txt", "zlast.txt",
                     "q/inner/locked/stuck.txt"] {
            try Data("x\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/\(file)")))
        }
        // Forty more siblings, so that whatever order the disk lists them in, some come after the folder that fails.
        let siblings = (0..<40).map { String(format: "s%02d.txt", $0) }
        for name in siblings {
            try Data("s\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/\(name)")))
        }
        // h3-sdk-int-6 (T+): the same below the top (`q/inner`, a level `removeBelow` empties), so the continuation
        // there is proved as well as the top's.
        let innerSiblings = (0..<40).map { "q/inner/" + String(format: "s%02d.txt", $0) }
        for name in innerSiblings {
            try Data("s\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/\(name)")))
        }
        let tipEntry = bench.replica.state.entries["d"]
        #expect(tipEntry != nil)
        #expect(chmod(bench.path("d/locked"), 0o300) == 0)
        defer { _ = chmod(bench.path("d/locked"), 0o700) }
        #expect(chmod(bench.path("d/q/inner/locked"), 0o300) == 0)
        defer { _ = chmod(bench.path("d/q/inner/locked"), 0o700) }

        let rollback = try #require(bench.replica.rollBack())

        // Everything that could go went, whatever its place in the listing.
        for gone in ["a", "m", "z", "first.txt", "zlast.txt"] + siblings + innerSiblings {
            #expect(!fm.fileExists(atPath: bench.path("d/\(gone)")), "\(gone) was left")
        }
        #expect(fm.fileExists(atPath: bench.path("d/locked/stuck.txt")))
        #expect(fm.fileExists(atPath: bench.path("d/q/inner/locked/stuck.txt")))
        // The outcome says it.
        #expect(!rollback.restored.contains("d"))
        #expect(bench.replica.state.partialPaths.contains("d"))
        #expect(bench.replica.state.entries["d"] == tipEntry)

        // Once the folder can be written, a rollback finishes the removal and records the path.
        #expect(chmod(bench.path("d/locked"), 0o700) == 0)
        #expect(chmod(bench.path("d/q/inner/locked"), 0o700) == 0)
        let again = try #require(bench.replica.rollBack())
        #expect(again.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "the tree is still there")
        #expect(bench.replica.state.entries["d"] == nil)
        #expect(!bench.replica.state.partialPaths.contains("d"))
    }

    // MARK: - h3-sdk-fix-9: what a rollback and an undo record; the walk's holding folder, fallback and bound (review sdk-5)

    /// A step fence carrying a native cut (an empty one, so the fence waits for no bytes): `HydrangeaLaneAdoption` rolls
    /// back only to a checkpoint that names a cut or a step checkpoint, and `Bench.fence` names neither. The frame number
    /// is the test's own (the replica only records it).
    static func fenceWithCut(_ bench: Bench) {
        _ = bench.replica.receive(
            LaneFrame(
                subject: bench.subject, epoch: bench.epoch, frameSeq: 1_000_000,
                nativeCut: NativeCut(
                    backend: .codex, backendSessionID: "b", relativePath: "r.jsonl", byteLength: 0, sha256: "",
                    stepIndex: 1),
                checkpointLaneOpSeq: bench.applied),
            sealer: Stream.sealer)
    }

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

    /// The other writer of `aNameMadeAfterItsFolderWasListedIsNotChased`: makes an empty folder `late-<n>` in the folder
    /// whose descriptor it is given.
    final class LateNames: @unchecked Sendable {
        private let lock = NSLock()
        private var next = 0

        func make(in directory: Int32) {
            lock.lock()
            let name = "late-\(next)"
            next += 1
            lock.unlock()
            _ = mkdirat(directory, name, 0o755)
        }

        var made: Int {
            lock.lock()
            defer { lock.unlock() }
            return next
        }
    }

    /// S8-3: the checkpoint held a FILE at `d`; on the disk `d` is now a folder holding a file, so the checkpoint's file
    /// cannot be written back (a rename onto a folder fails, for root too). The rollback leaves `d` out of `restored`,
    /// holds it as partial with the reason "not restored" (not "oversized": S8-8), keeps its entry (the tip's, which is
    /// what stood there before), and leaves the folder as it was and no temp file behind. Fails with the write's result
    /// ignored again (`LaneReplica.swift`, `restore`, `.file` branch: `guard written else { return .leftInPlace }`
    /// deleted): `restored` names `d`, the entry is the checkpoint's and `partialPaths` is empty.
    @Test func aCheckpointFileThatCannotBeWrittenBackIsNotRecordedAsRestored() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        let (first, firstData) = Self.write("d", "checkpoint\n")
        try bench.send([first], bytes: [firstData])
        let checkpointEntry = bench.replica.state.entries["d"]
        bench.fence()
        let (second, secondData) = Self.write("d", "tip\n")
        try bench.send([second], bytes: [secondData])
        let tipEntry = bench.replica.state.entries["d"]
        #expect(tipEntry != nil)
        #expect(tipEntry != checkpointEntry)
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        try Data("agent\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/inner.txt")))

        let rollback = try #require(bench.replica.rollBack())

        #expect(!rollback.restored.contains("d"))
        #expect(bench.replica.state.partialPaths == ["d"])
        #expect(bench.replica.state.partialReasons == ["d": "not restored"])
        #expect(bench.replica.state.entries["d"] == tipEntry)
        #expect(fm.contents(atPath: bench.path("d/inner.txt")) == Data("agent\n".utf8))
        #expect(try fm.contentsOfDirectory(atPath: bench.tree.path) == ["d"], "a temp file was left")
    }

    /// S8-3, the link branch: the checkpoint held a link `sub/k`; a link the agent planted at `sub` (to the outside folder)
    /// makes the path unreachable without passing a link, so the checkpoint's link cannot be made back (the gate refuses
    /// it). The rollback does not record it, drops its entry (nothing of the lane is at that path), holds it as "not
    /// restored", and touches nothing outside. Fails with the link's result ignored again (`restore`, `.symlink` branch:
    /// the `guard made else { … }` deleted): `restored` names `sub/k` and the entry is the checkpoint's link.
    @Test func aCheckpointLinkThatCannotBeMadeBackIsNotRecordedAsRestored() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        try bench.send([.symlink(path: "sub/k", target: "one")])
        bench.fence()
        try bench.send([.symlink(path: "sub/k", target: "two")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("sub"))
        try fm.createSymbolicLink(atPath: bench.path("sub"), withDestinationPath: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        let rollback = try #require(bench.replica.rollBack())

        #expect(!rollback.restored.contains("sub/k"))
        #expect(bench.replica.state.entries["sub/k"] == nil)
        #expect(bench.replica.state.partialPaths.contains("sub/k"))
        #expect(bench.replica.state.partialReasons["sub/k"] == "not restored")
        #expect(Self.snapshot(bench.outside) == before)
    }

    /// The review's end to end (sdk-5 §5): an adoption whose rollback left a path behind is refused (`partialPaths`),
    /// undone, and afterwards the disk and the state agree. A path the undo put back (`e.txt`) holds the tip's bytes and
    /// the tip's entry; the path that could be put back neither way (`d`, a folder holding one the walk cannot open) is
    /// named in `partialPaths` as "not restored", so no later adoption takes the tip as whole. Not as root. Fails with
    /// `undo`'s marking removed (`LaneReplica.swift`, `undo`: the line `if !left.isEmpty { state.partialPaths = … }`
    /// deleted): the undone state is the tip's with no partial path, while `d` on the disk is a folder.
    @Test(.enabled(if: geteuid() != 0, "root removes what a mode forbids"))
    func anAdoptionRefusedForAPathLeftBehindIsUndoneAndTheStateSaysSo() async throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        Self.fenceWithCut(bench)
        #expect(bench.replica.state.checkpoint?.nativeCut != nil)
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let (op, data) = Self.write("e.txt", "tip\n")
        try bench.send([op], bytes: [data])
        let tipD = bench.replica.state.entries["d"]
        let tipE = bench.replica.state.entries["e.txt"]
        #expect(tipD != nil)
        #expect(tipE != nil)
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d/locked"), withIntermediateDirectories: true)
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/locked/stuck.txt")))
        #expect(chmod(bench.path("d/locked"), 0o300) == 0)
        defer { _ = chmod(bench.path("d/locked"), 0o700) }

        let request = HydrangeaLaneAdoption.Request(
            replica: bench.replica, repoPath: bench.root.appendingPathComponent("repo").path,
            destination: bench.root.appendingPathComponent("destination"), branch: "b", ownerDeviceID: "owner",
            worktreeName: "w")
        do {
            _ = try await HydrangeaLaneAdoption().adopt(request)
            Issue.record("the adoption went ahead over a path its rollback left behind")
        } catch let failure as HydrangeaLaneAdoption.Failure {
            #expect(failure == .partialPaths(["d"]))
        }

        // What was put back is recorded as the tip's; what was not is named.
        #expect(fm.contents(atPath: bench.path("e.txt")) == Data("tip\n".utf8))
        #expect(bench.replica.state.entries["e.txt"] == tipE)
        #expect(fm.fileExists(atPath: bench.path("d/locked/stuck.txt")))
        #expect(bench.replica.state.entries["d"] == tipD)
        #expect(bench.replica.state.partialPaths == ["d"])
        #expect(bench.replica.state.partialReasons == ["d": "not restored"])
    }

    /// S8-4: where the volume does not support the exclusive rename (made to answer `ENOTSUP` by the DEBUG seam
    /// `LaneRemovalProbe.exclusiveRenameUnsupported`), a tree far deeper than the descriptor bound is still removed whole,
    /// through the look-then-rename fallback, and nothing outside is touched. Fails on the Mac with the fallback removed
    /// (`LaneReplica.swift`, `moveUp`, Darwin branch: the condition of `guard code == ENOTSUP || … else { continue }`
    /// made `false`, so `ENOTSUP` is returned as the move's failure): `d` stays and is partial. Linux always takes that
    /// branch, so there the test pins the outcome only. DEBUG builds (the seam).
    @Test func whereTheExclusiveRenameIsUnsupportedADeepTreeIsStillRemoved() throws {
        #if DEBUG
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        try Self.makeChain(under: bench.path("d"), name: "x", depth: 120, link: bench.outside.path)
        let before = Self.snapshot(bench.outside)

        let outcome = LaneRemovalProbe.$exclusiveRenameUnsupported.withValue(true) { bench.replica.rollBack() }
        let rollback = try #require(outcome)

        #expect(rollback.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "the deep tree is still there")
        #expect(bench.replica.state.partialPaths.isEmpty)
        #expect(Self.snapshot(bench.outside) == before)
        #endif
    }

    /// S8-6: another writer makes a new name in each folder right after the walk listed it (the DEBUG seam
    /// `LaneRemovalProbe.afterListing`). The walk lists each folder once and does not chase the new names: it ends at
    /// once with an honest failure (`d` is not restored, it is partial, the new names are there, everything that was
    /// listed is gone), after exactly one listing per folder of the tree. Fails with round 8's pass loop (the top listed
    /// again until nothing is left that has not failed): the writer adds a name after every new listing, so that walk
    /// runs to its pass bound (thousands of listings, then `EBUSY`). DEBUG builds (the seam).
    @Test func aNameMadeAfterItsFolderWasListedIsNotChased() throws {
        #if DEBUG
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        for folder in ["a", "b", "c"] {
            try fm.createDirectory(atPath: bench.path("d/\(folder)"), withIntermediateDirectories: true)
            try Data("f\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/\(folder)/f.txt")))
        }
        try Data("top\n".utf8).write(to: URL(fileURLWithPath: bench.path("d/top.txt")))
        let probe = LaneRemovalPeak()
        let writer = LateNames()

        let hook: @Sendable (Int32) -> Void = { directory in writer.make(in: directory) }
        let outcome = LaneRemovalProbe.$peak.withValue(probe) {
            LaneRemovalProbe.$afterListing.withValue(hook) { bench.replica.rollBack() }
        }
        let rollback = try #require(outcome)

        #expect(probe.listings == 4, "\(probe.listings) listings for 4 folders")
        #expect(writer.made == 4)
        #expect(!rollback.restored.contains("d"))
        #expect(bench.replica.state.partialPaths.contains("d"))
        for gone in ["a/f.txt", "b/f.txt", "c/f.txt", "top.txt"] {
            #expect(!fm.fileExists(atPath: bench.path("d/\(gone)")), "\(gone) was left")
        }
        let top = try fm.contentsOfDirectory(atPath: bench.path("d")).sorted()
        #expect(top.count == 4 && Array(top.prefix(3)) == ["a", "b", "c"] && top[3].hasPrefix("late-"), "\(top)")
        for folder in ["a", "b", "c"] {
            let inside = try fm.contentsOfDirectory(atPath: bench.path("d/\(folder)"))
            #expect(inside.count == 1 && inside[0].hasPrefix("late-"), "\(folder): \(inside)")
        }
        #endif
    }

    /// The honest-use loss of review sdk-5 §4: a read-only tree in a path a rollback removes (Go makes its module cache
    /// 0555 folders of 0444 files), deeper than the descriptor bound so that read-only folders are moved up too, is removed
    /// whole and recorded as restored, instead of refusing every adoption until someone makes it writable by hand. Not as
    /// root (root removes it anyway). Fails with `makeOwnerWritable`'s `fchmod` deleted (`LaneReplica.swift`): the first
    /// file cannot be unlinked (`EACCES`), `d` stays and is partial.
    @Test(.enabled(if: geteuid() != 0, "root removes what a mode forbids"))
    func aReadOnlyFolderInARolledBackPathIsRemoved() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        let fm = FileManager.default
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        var folders: [String] = []
        var path = bench.path("d/cache")
        for level in 0..<24 {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
            try Data("module \(level)\n".utf8).write(to: URL(fileURLWithPath: path + "/f.go"))
            #expect(chmod(path + "/f.go", 0o444) == 0)
            folders.append(path)
            path += "/m"
        }
        for folder in folders.reversed() { #expect(chmod(folder, 0o555) == 0) }
        defer { for folder in folders { _ = chmod(folder, 0o755) } }

        let rollback = try #require(bench.replica.rollBack())

        #expect(rollback.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "the read-only tree is still there")
        #expect(bench.replica.state.partialPaths.isEmpty)
    }

    /// The walk's other callers (review sdk-5 §5): `LaneFolder.remove()` (`removeRoot`) and `LaneFolder.removeEntry`
    /// (`removeChild`) go on past an entry they cannot remove (a folder the walk cannot open), report the failure, and
    /// leave only that entry: the siblings and a deep chain (moved up) are gone, and so is the holding folder the moves
    /// used. Once the entry can be removed, the same call finishes. Nothing outside is touched. Not as root. Fails with
    /// the holding folder kept (`emptyRemovalTop`: the final `unlinkat(top, removalHoldingName, AT_REMOVEDIR)` deleted:
    /// `.nucleic` is left beside `locked`), and, unless the disk lists `locked` last of 22 entries, with the top's
    /// continuation removed (`emptyRemovalTop`: `failed.append(…)` replaced by `return code`).
    @Test(.enabled(if: geteuid() != 0, "root removes what a mode forbids"))
    func theWalksOtherCallersGoOnPastAFailureAndReportIt() throws {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("lane-walk-callers-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let outside = base.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep\n".utf8).write(to: outside.appendingPathComponent("keep.txt"))
        let before = Self.snapshot(outside)
        // A deep chain (moved up, with a link to `outside` at every level), twenty siblings, and a folder the walk
        // cannot open (no read bit) holding a file. Returns that folder's path.
        func build(_ folder: URL) throws -> String {
            try fm.createDirectory(at: folder.appendingPathComponent("deep"), withIntermediateDirectories: true)
            try Self.makeChain(
                under: folder.appendingPathComponent("deep").path, name: "x", depth: 40, link: outside.path)
            for index in 0..<20 {
                try Data("s\n".utf8).write(to: folder.appendingPathComponent("s\(index).txt"))
            }
            let locked = folder.appendingPathComponent("locked")
            try fm.createDirectory(at: locked, withIntermediateDirectories: false)
            try Data("x\n".utf8).write(to: locked.appendingPathComponent("stuck.txt"))
            #expect(chmod(locked.path, 0o300) == 0)
            return locked.path
        }

        // `removeRoot`: the lane's folder itself.
        let lane = base.appendingPathComponent("lane")
        let lockedInRoot = try build(lane)
        defer { _ = chmod(lockedInRoot, 0o700) }
        let folder = LaneFolder(root: lane, anchor: base)
        #expect(throws: LaneFileError.self) { try folder.remove() }
        #expect(try fm.contentsOfDirectory(atPath: lane.path) == ["locked"])
        #expect(chmod(lockedInRoot, 0o700) == 0)
        try folder.remove()
        #expect(!fm.fileExists(atPath: lane.path))

        // `removeChild`: one entry of the folder.
        let child = lane.appendingPathComponent("child")
        let lockedInChild = try build(child)
        defer { _ = chmod(lockedInChild, 0o700) }
        let parent = LaneFolder(root: lane, anchor: base)
        #expect(throws: LaneFileError.self) { try parent.removeEntry("child") }
        #expect(try fm.contentsOfDirectory(atPath: child.path) == ["locked"])
        #expect(chmod(lockedInChild, 0o700) == 0)
        try parent.removeEntry("child")
        #expect(!fm.fileExists(atPath: child.path))
        #expect(try fm.contentsOfDirectory(atPath: lane.path).isEmpty)
        #expect(Self.snapshot(outside) == before)
    }

    /// S8-7: a folder moved up and then left behind (something in it cannot be removed; a crash between the move and the
    /// removal leaves the same) sits in the removed path's holding folder `.nucleic`, where the capture never looks: every
    /// path left under the lane is one `LaneCapturer.isGitInternal` leaves out, and nothing named `.nucleic-rm-…` sits
    /// anywhere else. A later rollback, once the entry can be removed, finds the leftover there and removes it with the
    /// rest. Not as root. Fails with round 8's destination (`moveUp` renaming into the top's own descriptor instead of
    /// `openHolding`'s): `d/.nucleic-rm-…/x/…` is left, which the capture would list.
    @Test(.enabled(if: geteuid() != 0, "root removes what a mode forbids"))
    func aLeftoverOfTheMoveUpIsNeverCapturedAndALaterRollbackRemovesIt() throws {
        let bench = try Bench(options: { _ in LaneReplicaOptions(journal: true) })
        defer { bench.cleanup() }
        let fm = FileManager.default
        defer {
            for path in Self.entries(under: bench.tree.path) where path.hasSuffix("locked") {
                _ = chmod(bench.path(path), 0o700)
            }
        }
        try bench.start()
        bench.fence()
        try bench.send([.symlink(path: "d", target: "nowhere")])
        try fm.removeItem(atPath: bench.path("d"))
        try fm.createDirectory(atPath: bench.path("d"), withIntermediateDirectories: false)
        // Thirty levels: the folder at level 16 is moved up, and the one that cannot be opened sits ten levels inside it.
        try Self.makeChain(under: bench.path("d"), name: "x", depth: 30, link: bench.outside.path)
        let level25 = bench.path("d/" + Array(repeating: "x", count: 25).joined(separator: "/"))
        try fm.createDirectory(atPath: level25 + "/locked", withIntermediateDirectories: false)
        try Data("x\n".utf8).write(to: URL(fileURLWithPath: level25 + "/locked/stuck.txt"))
        #expect(chmod(level25 + "/locked", 0o300) == 0)
        let before = Self.snapshot(bench.outside)

        let rollback = try #require(bench.replica.rollBack())
        #expect(!rollback.restored.contains("d"))

        // What is left is only under `d/.nucleic`, which the capture leaves out.
        let left = Self.entries(under: bench.tree.path)
        #expect(left.contains("d"))
        #expect(left.contains { $0.hasSuffix("/locked") }, "\(left)")
        for path in left where path != "d" {
            #expect(path == "d/.nucleic" || path.hasPrefix("d/.nucleic/"), "\(path) is outside the holding folder")
            #expect(LaneCapturer.isGitInternal(path), "\(path) would be captured")
        }

        // A later rollback finds the leftover and removes it with the rest.
        let locked = try #require(left.first { $0.hasSuffix("/locked") })
        #expect(chmod(bench.path(locked), 0o700) == 0)
        let again = try #require(bench.replica.rollBack())
        #expect(again.restored.contains("d"))
        #expect((try? fm.attributesOfItem(atPath: bench.path("d"))) == nil, "the leftover is still there")
        #expect(Self.snapshot(bench.outside) == before)
    }

    #if canImport(Musl)
    /// S8-5: the musl twin of `onLinuxTheLaneRootsVolumeTypeIsRead`, which is `#if canImport(Glibc)` and so compiles out
    /// of a fully static musl build (the shipped Linux daemon's). There the type is read by `fstatfs` called directly
    /// (no dynamic loader to look it up with): it is read (not nil), the replica agrees with the rule, it never reads
    /// case-sensitive where the disk folds, and on a volume of a known case-sensitive type without the per-folder flag
    /// (ext4, tmpfs, overlay: run it there) it reads CASE-SENSITIVE, which round 8 never did on musl. Fails with musl
    /// sent back to "folds" (`LaneReplica.swift`, `foldsLetterCase`: `#elseif canImport(Glibc) || canImport(Musl)` made
    /// `#elseif canImport(Glibc)`, so musl takes the `#else`): the second and the last `#expect`.
    @Test func onMuslTheLaneRootsVolumeTypeIsReadDirectly() throws {
        let bench = try Bench()
        defer { bench.cleanup() }
        let descriptor = open(bench.tree.path, O_RDONLY | O_DIRECTORY)
        try #require(descriptor >= 0)
        defer { _ = close(descriptor) }
        let type = LaneVolumeCase.fileSystemType(descriptor)
        #expect(type != nil, "fstatfs of the lane root answered nothing")
        let flagged: Bool
        #if arch(x86_64) || arch(arm64)
        var flags = 0
        let got = withUnsafeMutablePointer(to: &flags) {
            ioctl(descriptor, 0x8008_6601 as UInt, UnsafeMutableRawPointer($0))
        }
        flagged = got == 0 && flags & 0x4000_0000 != 0
        #else
        flagged = false
        #endif
        let diskFolds = try Self.diskFoldsCase(in: bench.tree)
        let described = "type \(type.map { "0x" + String($0, radix: 16) } ?? "nil"), flag \(flagged)"
        #expect(
            bench.replica.volumeFoldsCase == LaneVolumeCase.linuxFolds(fileSystemType: type, caseFoldFlag: flagged),
            "\(described)")
        #expect(bench.replica.volumeFoldsCase || !diskFolds, "never case-sensitive where the disk folds")
        if let type, LaneVolumeCase.caseSensitiveLinuxTypes[type] != nil, !flagged {
            #expect(!bench.replica.volumeFoldsCase, "a known case-sensitive volume read as folding: \(described)")
        }
    }
    #endif
}
