import Foundation
import HydrangeaCore
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A step fence a follower accepted: its lane had applied every op through `laneOpSeq` when it
/// took it, so the checkpoint (or native cut, or bare turn boundary) and the lane are one cut.
public struct LaneAcceptedCheckpoint: Codable, Sendable, Equatable {
    public var laneOpSeq: UInt64
    public var transcriptSeq: UInt64?
    public var stepIndex: Int?
    public var checkpoint: AgentStepCheckpoint?
    public var nativeCut: NativeCut?
    /// The undo journal's segment the fence opened: rolling back to this cut restores every
    /// segment from it onwards (B5 §3.6). Nil when the replica keeps no journal.
    public var journalSegment: UInt64?
    /// The lane's base when the fence was accepted: where HEAD returns on a rollback.
    public var base: String?

    public init(
        laneOpSeq: UInt64, transcriptSeq: UInt64? = nil, stepIndex: Int? = nil,
        checkpoint: AgentStepCheckpoint? = nil, nativeCut: NativeCut? = nil,
        journalSegment: UInt64? = nil, base: String? = nil
    ) {
        self.laneOpSeq = laneOpSeq
        self.transcriptSeq = transcriptSeq
        self.stepIndex = stepIndex
        self.checkpoint = checkpoint
        self.nativeCut = nativeCut
        self.journalSegment = journalSegment
        self.base = base
    }

    /// Where the backend's native resume file is cut for this checkpoint: the Claude `NativeCut`
    /// when there is one, else the Codex checkpoint's own native position (its rollout length and
    /// digest at the step). Nil when neither names a length. The fence waits for the lane's
    /// native copy to hold it, and a promotion places the copy cut at it.
    public var nativeBoundary: NativeCut? {
        if let nativeCut { return nativeCut }
        guard let checkpoint, let relativePath = checkpoint.native.relativePath,
            let byteLength = checkpoint.native.byteLength
        else { return nil }
        return NativeCut(
            backend: checkpoint.backend, backendSessionID: checkpoint.native.backendSessionID,
            relativePath: relativePath, byteLength: byteLength,
            sha256: checkpoint.native.sha256 ?? "", stepIndex: checkpoint.stepIndex)
    }
}

/// What a follower keeps about its lane between frames and across relaunches (`lane.json`).
public struct LaneReplicaState: Codable, Sendable, Equatable {
    public var subject: LaneSubject
    /// Nil until the first reset completes: before it, the follower has no cursor to offer.
    public var epoch: UInt64?
    public var appliedOpSeq: UInt64
    public var base: String?
    public var ownerGeneration: UInt64?
    /// Paths over the owner's size limit, held by digest only.
    public var partialPaths: [String]
    public var entries: [String: LaneEntry]
    public var checkpoint: LaneAcceptedCheckpoint?
    /// Paths read from disk when the lane opened over files already there (a root checkout, or
    /// a lane directory left by an earlier run) and not yet confirmed by a reset: a protected
    /// replica backs any of them up before the first reset changes it.
    public var seededPaths: [String]?

    public init(subject: LaneSubject) {
        self.subject = subject
        appliedOpSeq = 0
        partialPaths = []
        entries = [:]
    }

    public var cursor: LaneCursor? { epoch.map { LaneCursor(epoch: $0, opSeq: appliedOpSeq) } }
    public var treeID: String { LaneEntry.treeID(entries) }
}

/// What handling one frame did, and what the follower should do next.
public struct LaneReceipt: Sendable, Equatable {
    /// Send this back to the owner (progress, or chunks the follower lacks).
    public var ack: LaneAck?
    /// The follower must attach again: from its cursor (a gap or a stale epoch), or from nothing
    /// when `resetRequired` (its lane drifted from the owner's).
    public var reattach = false
    public var resetRequired = false
    public var ended: LaneEndReason?
    public var accepted: LaneAcceptedCheckpoint?
    /// Files written or removed by this frame (a reset into an equal lane writes none).
    public var filesWritten = 0
    public var opsApplied = 0
    public var completedReset = false
    /// A frame with nothing past its header: the 5 s keepalive.
    public var keepalive = false
    /// Every path this frame wrote, with the digest now there (nil: removed). A host that also
    /// captures the same tree records these as apply echoes.
    public var touched: [String: String?] = [:]
    /// Local edits a protected replica moved aside before overwriting them.
    public var backedUp: [String] = []
}

/// How a replica treats the tree it writes into.
public struct LaneReplicaOptions: Sendable, Equatable {
    /// Keep an undo journal (session lanes on a standby): promotion can then roll back to the
    /// last accepted checkpoint.
    public var journal: Bool
    /// Where a replica writing into a tree someone edits (a root checkout) moves a local version
    /// before replacing or removing it: "the host wins, keeping a backup of the local version".
    /// Nil: the tree is the replica's own and is simply overwritten.
    public var backupRoot: URL?

    public init(journal: Bool = false, backupRoot: URL? = nil) {
        self.journal = journal
        self.backupRoot = backupRoot
    }
}

/// What `LaneReplica.rollBack()` replaced, so an aborted adoption can put the tip back.
public struct LaneRollback: Sendable, Equatable {
    public var restored: [String]
    fileprivate var redo: URL
    fileprivate var state: LaneReplicaState
}

/// The follower side of a lane (B5 §3.2): applies a sealed op stream to a directory, in `opSeq`
/// order, each path through a temp file and a rename.
///
/// - **Cursor resume.** After a short gap the follower re-attaches with its cursor and the owner
///   replays from its ring.
/// - **Reset.** After a long one (or a new epoch, or no cursor at all) the owner sends a listing.
///   Paths whose content already matches are left alone, only chunks the cache lacks are asked
///   for, and the lane then resumes from the listing's `opSeq`. Resets need no shard-store
///   stream kind: durability still comes only from the worktreeSnapshot chain.
/// - **Step fence.** A frame carrying `checkpointLaneOpSeq` is accepted only once every op through
///   it has applied, and, when the owner sent its tree ID, only when this lane's tree matches it.
///   A mismatch is drift: the follower resets rather than hold a lane that looks live and is wrong.
///   A fence also waits for its native bytes (the cut's length and digest) and for whatever the
///   caller's `ready` check says about the transcript, so an accepted cut is always consistent.
/// - **Undo journal** (session lanes): the pre-image of every path written since the last
///   accepted fence, so promotion can roll back to that cut (`rollBack()`), and undo the rollback
///   again (`undo(_:)`) if adoption is aborted.
///
/// The tree may be a plain directory or a git worktree (`LaneWorktree`): the replica never
/// touches `.git`, and the node moves the worktree's HEAD to the lane's base.
public final class LaneReplica: @unchecked Sendable {
    public let treeRoot: URL
    public let stateRoot: URL
    public let cache: LaneChunkCache
    public let options: LaneReplicaOptions
    public private(set) var state: LaneReplicaState
    public let journal: LaneUndoJournal?

    private struct PendingReset {
        var epoch: UInt64
        var reset: LaneReset
        var entries: [String: LaneEntry] = [:]
        var base: String?
        var treeID: String?
        var complete = false
    }

    private struct PendingFence {
        var accepted: LaneAcceptedCheckpoint
        var treeID: String?
        var treeChecked = false
    }

    private var pendingReset: PendingReset?
    private var pendingOps: [UInt64: LaneOp] = [:]
    private var pendingFences: [PendingFence] = []
    /// Resets completed since this replica was opened, and resumes that needed none, for the
    /// drills' "the first heal resumed by cursor, the second reset" checks.
    public private(set) var resetsCompleted = 0
    /// Every chunk this replica received in a frame, counted once per frame it rode in.
    public private(set) var chunksReceived = 0
    private var touched: [String: String?] = [:]
    private var backedUp: [String] = []
    private var backupStamp: String?

    public init(
        subject: LaneSubject, treeRoot: URL, stateRoot: URL, cache: LaneChunkCache,
        options: LaneReplicaOptions = LaneReplicaOptions()
    ) {
        self.treeRoot = treeRoot
        self.stateRoot = stateRoot
        self.cache = cache
        self.options = options
        let fm = FileManager.default
        try? fm.createDirectory(at: treeRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: stateRoot.appendingPathComponent("lane.json")),
            let saved = try? JSONDecoder().decode(LaneReplicaState.self, from: data),
            saved.subject == subject
        {
            state = saved
        } else {
            state = LaneReplicaState(subject: subject)
        }
        journal = options.journal
            ? LaneUndoJournal(directory: stateRoot.appendingPathComponent("undo")) : nil
    }

    public var cursor: LaneCursor? { state.cursor }
    public var treeID: String { state.treeID }
    public var isResetting: Bool { pendingReset != nil }
    /// Whether the lane needs its tree read from disk before the first reset (`seed(_:)`).
    public var needsSeed: Bool { state.epoch == nil && state.entries.isEmpty }

    /// Forgets the epoch so the next attach asks for a reset (the files stay: a reset into an
    /// equal tree rewrites nothing).
    public func dropCursor() {
        state.epoch = nil
        pendingOps.removeAll()
        pendingFences.removeAll()
        pendingReset = nil
        persist()
    }

    public func setOwnerGeneration(_ generation: UInt64?) {
        guard state.ownerGeneration != generation else { return }
        state.ownerGeneration = generation
        persist()
    }

    /// Takes the files already in the tree as the lane's starting point, so the first reset
    /// rewrites only what differs and removes what the owner does not have. Call only while
    /// `needsSeed`; the entries come from `LaneCapturer.seed` over the tree with the lane's key.
    public func seed(_ entries: [String: LaneEntry]) {
        guard needsSeed, !entries.isEmpty else { return }
        state.entries = entries
        state.seededPaths = entries.keys.sorted()
        persist()
    }

    /// The lane's copy of a native resume file, when it is held.
    public func nativeFile(_ relativePath: String) -> URL? {
        guard let url = nativeURL(relativePath),
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    /// Every native resume file the lane holds a copy of, by its path relative to the backend's
    /// home, sorted. A promotion with no checkpoint naming the file (a turn-boundary cut) places
    /// the one the lane holds.
    public var nativeRelativePaths: [String] {
        let root = stateRoot.appendingPathComponent("native").standardizedFileURL
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey])
        else { return [] }
        var paths: [String] = []
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            let full = url.standardizedFileURL.path
            if full.hasPrefix(prefix) { paths.append(String(full.dropFirst(prefix.count))) }
        }
        return paths.sorted()
    }

    // MARK: - Frames

    /// Handles one frame. `ready` is asked about each fence whose ops have all applied, after the
    /// replica's own checks (tree ID, native bytes): the node answers whether its transcript
    /// mirror holds through the fence's `transcriptSeq`. A fence it refuses stays pending and is
    /// asked again with the next frame.
    public func receive(
        _ frame: LaneFrame, sealer: LaneSealer,
        ready: ((LaneAcceptedCheckpoint) -> Bool)? = nil
    ) -> LaneReceipt {
        touched.removeAll()
        backedUp.removeAll()
        var receipt = handle(frame, sealer: sealer, ready: ready)
        receipt.touched = touched
        receipt.backedUp = backedUp
        return receipt
    }

    private func handle(
        _ frame: LaneFrame, sealer: LaneSealer, ready: ((LaneAcceptedCheckpoint) -> Bool)?
    ) -> LaneReceipt {
        var receipt = LaneReceipt()
        if let end = frame.end {
            receipt.ended = end.reason.effective
            return receipt
        }
        var batch: LaneBatch?
        if let sealed = frame.sealedOps {
            do {
                batch = try sealer.open(sealed, keyGeneration: frame.keyGeneration)
            } catch {
                // A frame this lane cannot open leaves a hole: start over from a listing.
                receipt.reattach = true
                receipt.resetRequired = true
                return receipt
            }
        }
        if let reset = frame.reset {
            pendingReset = PendingReset(epoch: frame.epoch, reset: reset, base: reset.base)
            pendingOps.removeAll()
            pendingFences.removeAll()
        } else if let pending = pendingReset {
            guard frame.epoch == pending.epoch else {
                receipt.reattach = true
                return receipt
            }
        } else if frame.epoch != state.epoch {
            // A frame from an epoch this lane never reset into: the owner restarted.
            receipt.reattach = true
            receipt.resetRequired = true
            return receipt
        }

        var progressed = frame.reset != nil
        if let batch {
            for (id, bytes) in batch.chunks {
                cache.put(id, bytes)
                chunksReceived += 1
            }
            if let part = batch.snapshot, var pending = pendingReset {
                pending.entries.merge(part.entries) { _, new in new }
                if part.base != nil { pending.base = part.base }
                pending.treeID = part.treeID
                if part.last { pending.complete = true }
                pendingReset = pending
            }
            let floor = pendingReset?.reset.opSeq ?? state.appliedOpSeq
            for record in batch.ops where record.opSeq > floor {
                pendingOps[record.opSeq] = record.op
            }
            progressed = progressed || !batch.ops.isEmpty || !batch.chunks.isEmpty
        }
        if let laneOpSeq = frame.checkpointLaneOpSeq {
            // Ops after the fence belong to the next journal segment.
            let segment = journal?.boundary()
            pendingFences.append(PendingFence(
                accepted: LaneAcceptedCheckpoint(
                    laneOpSeq: laneOpSeq, transcriptSeq: frame.checkpointTranscriptSeq,
                    stepIndex: frame.checkpoint?.stepIndex ?? frame.nativeCut?.stepIndex,
                    checkpoint: frame.checkpoint, nativeCut: frame.nativeCut,
                    journalSegment: segment),
                treeID: batch?.treeID))
            progressed = true
        }
        if !progressed && batch == nil {
            receipt.keepalive = true
            // A fence waiting on the transcript may be ready now.
            drainFences(&receipt, ready: ready)
            if receipt.accepted != nil { persist() }
            return receipt
        }

        var missing = Set<String>()
        drain(&receipt, missing: &missing, ready: ready)
        if receipt.reattach { return receipt }
        persist()
        if let pending = pendingReset {
            // Mid-reset the cursor is the reset's epoch, not the one this lane is leaving.
            receipt.ack = LaneAck(
                subject: state.subject, epoch: pending.epoch, frameSeq: frame.frameSeq,
                appliedOpSeq: 0, missingChunks: missing.sorted())
        } else if let epoch = state.epoch {
            receipt.ack = LaneAck(
                subject: state.subject, epoch: epoch, frameSeq: frame.frameSeq,
                appliedOpSeq: state.appliedOpSeq,
                transcriptSeq: state.checkpoint?.transcriptSeq,
                checkpointStepIndex: state.checkpoint?.stepIndex,
                missingChunks: missing.sorted())
        }
        return receipt
    }

    /// Asks pending fences again outside a frame (the transcript caught up on its own).
    public func retryFences(ready: ((LaneAcceptedCheckpoint) -> Bool)? = nil)
        -> LaneAcceptedCheckpoint?
    {
        var receipt = LaneReceipt()
        drainFences(&receipt, ready: ready)
        if receipt.accepted != nil { persist() }
        return receipt.accepted
    }

    private func drain(
        _ receipt: inout LaneReceipt, missing: inout Set<String>,
        ready: ((LaneAcceptedCheckpoint) -> Bool)?
    ) {
        if let pending = pendingReset {
            guard pending.complete else { return }
            let needed = pending.entries.compactMap { path, entry -> [String]? in
                if let current = state.entries[path], current.sameContent(as: entry) { return nil }
                return entry.chunks
            }.flatMap { $0 }
            missing = Set(needed.filter { !cache.contains($0) })
            guard missing.isEmpty else { return }
            finishReset(pending, &receipt)
            if receipt.reattach { return }
        }
        while let op = pendingOps[state.appliedOpSeq + 1] {
            let lacking = op.chunkIDs.filter { !cache.contains($0) }
            if !lacking.isEmpty {
                missing.formUnion(lacking)
                break
            }
            switch apply(op) {
            case .applied(let files):
                receipt.filesWritten += files
            case .missing(let ids):
                missing.formUnion(ids)
                return
            }
            pendingOps[state.appliedOpSeq + 1] = nil
            state.appliedOpSeq += 1
            receipt.opsApplied += 1
        }
        if missing.isEmpty, let lowest = pendingOps.keys.min(), lowest > state.appliedOpSeq + 1 {
            // A hole no frame on this connection will fill: replay from the cursor.
            receipt.reattach = true
            return
        }
        drainFences(&receipt, ready: ready)
    }

    /// Fences whose ops have all applied, oldest first. A fence whose native bytes or transcript
    /// are not there yet waits; a later fence that is ready is accepted past it (it is the newer
    /// cut), and the older one is dropped.
    private func drainFences(
        _ receipt: inout LaneReceipt, ready: ((LaneAcceptedCheckpoint) -> Bool)?
    ) {
        var index = 0
        while index < pendingFences.count,
            pendingFences[index].accepted.laneOpSeq <= state.appliedOpSeq
        {
            let fence = pendingFences[index]
            if !fence.treeChecked {
                pendingFences[index].treeChecked = true
                if let expected = fence.treeID, fence.accepted.laneOpSeq == state.appliedOpSeq,
                    expected != state.treeID
                {
                    receipt.reattach = true
                    receipt.resetRequired = true
                    return
                }
            }
            guard nativeReady(fence.accepted.nativeBoundary), ready?(fence.accepted) ?? true else {
                index += 1
                continue
            }
            pendingFences.removeFirst(index + 1)
            index = 0
            var accepted = fence.accepted
            accepted.base = state.base
            state.checkpoint = accepted
            receipt.accepted = accepted
            if let segment = fence.accepted.journalSegment { journal?.accept(segment: segment) }
        }
    }

    /// Whether the lane's native copy holds the cut: at least `byteLength` bytes whose prefix of
    /// that length has the cut's digest. A cut with no digest asks only for the length.
    private func nativeReady(_ cut: NativeCut?) -> Bool {
        guard let cut, cut.byteLength > 0 else { return true }
        guard let url = nativeURL(cut.relativePath),
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Int(cut.byteLength)),
            UInt64(data.count) == cut.byteLength
        else { return false }
        return cut.sha256.isEmpty || HydrangeaLaneKey.digest(data) == cut.sha256.lowercased()
    }

    private func finishReset(_ pending: PendingReset, _ receipt: inout LaneReceipt) {
        var written = 0
        for path in state.entries.keys.sorted() where pending.entries[path] == nil {
            remove(path)
            written += 1
        }
        for path in pending.entries.keys.sorted() {
            let entry = pending.entries[path]!
            if let current = state.entries[path], current.sameContent(as: entry),
                current.chunks != nil || entry.chunks == nil
            {
                state.entries[path] = entry
                continue
            }
            if case .missing(let ids) = apply(entry.op(at: path)) {
                // A chunk in the cache did not assemble to the digest: ask for it afresh.
                receipt.reattach = true
                receipt.resetRequired = true
                for id in ids { cache.remove(id) }
                return
            }
            written += 1
        }
        state.entries = pending.entries
        state.partialPaths = pending.entries.filter { $0.value.kind == .file && $0.value.chunks == nil }
            .keys.sorted()
        state.epoch = pending.epoch
        state.appliedOpSeq = pending.reset.opSeq
        state.base = pending.base
        state.seededPaths = nil
        pendingReset = nil
        resetsCompleted += 1
        receipt.filesWritten += written
        receipt.completedReset = true
        pendingOps = pendingOps.filter { $0.key > state.appliedOpSeq }
    }

    // MARK: - Rollback (B5 §3.6)

    /// Rolls the lane back to its accepted checkpoint by replaying the undo journal, and returns
    /// what it replaced so `undo(_:)` can put the tip back. Nil when there is no checkpoint, no
    /// journal, or a reset is half-applied. The replica must not receive frames meanwhile.
    public func rollBack() -> LaneRollback? {
        guard let journal, pendingReset == nil, let checkpoint = state.checkpoint,
            let segment = checkpoint.journalSegment
        else { return nil }
        let plan = journal.restorePlan(to: segment)
        let redo = stateRoot.appendingPathComponent("redo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: redo, withIntermediateDirectories: true)
        let saved = state
        let tipJournal = LaneUndoJournal(directory: redo)
        for record in plan {
            tipJournal.preserve(record.path, entry: state.entries[record.path], root: treeRoot)
            restore(record, from: journal)
        }
        state.partialPaths = state.entries.filter { $0.value.kind == .file && $0.value.chunks == nil }
            .keys.sorted()
        state.appliedOpSeq = checkpoint.laneOpSeq
        if let base = checkpoint.base { state.base = base }
        pendingOps.removeAll()
        pendingFences.removeAll()
        persist()
        return LaneRollback(restored: plan.map(\.path), redo: redo, state: saved)
    }

    /// Puts back the tip a `rollBack()` replaced: an aborted adoption leaves the lane as it was.
    public func undo(_ rollback: LaneRollback) {
        let tipJournal = LaneUndoJournal(directory: rollback.redo)
        for record in tipJournal.restorePlan(to: 0) { restore(record, from: tipJournal) }
        state = rollback.state
        persist()
        try? FileManager.default.removeItem(at: rollback.redo)
    }

    /// Forgets a rollback's saved tip once the adoption it served committed.
    public func commit(_ rollback: LaneRollback) {
        try? FileManager.default.removeItem(at: rollback.redo)
    }

    private func restore(_ record: LaneUndoJournal.Record, from journal: LaneUndoJournal) {
        guard let url = safeURL(record.path) else { return }
        let fm = FileManager.default
        guard let entry = record.entry else {
            try? fm.removeItem(at: url)
            prune(url.deletingLastPathComponent())
            state.entries[record.path] = nil
            return
        }
        switch entry.kind {
        case .symlink:
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: url)
            try? fm.createSymbolicLink(atPath: url.path, withDestinationPath: entry.target ?? "")
        case .file:
            if let data = journal.bytes(of: record) {
                _ = write(data, to: record.path, executable: entry.executable)
            } else {
                try? fm.removeItem(at: url)
            }
        }
        state.entries[record.path] = entry
    }

    // MARK: - Apply

    private enum ApplyResult { case applied(Int), missing([String]) }

    private func apply(_ op: LaneOp) -> ApplyResult {
        switch op {
        case .write(let path, let executable, let size, let digest, let chunks):
            let entry = LaneEntry(
                kind: .file, executable: executable, size: size, digest: digest, chunks: chunks)
            guard let chunks else {
                prepare(path)
                remove(path, prepared: true)
                state.entries[path] = entry
                if !state.partialPaths.contains(path) {
                    state.partialPaths.append(path)
                    state.partialPaths.sort()
                }
                return .applied(1)
            }
            var data = Data(capacity: Int(size))
            for id in chunks {
                guard let bytes = cache.get(id) else { return .missing([id]) }
                data.append(bytes)
            }
            guard HydrangeaLaneKey.digest(data) == digest else {
                for id in chunks { cache.remove(id) }
                return .missing(chunks)
            }
            prepare(path)
            guard write(data, to: path, executable: executable) else { return .applied(0) }
            state.entries[path] = entry
            state.partialPaths.removeAll { $0 == path }
            touched[path] = digest
            return .applied(1)
        case .symlink(let path, let target):
            guard let url = safeURL(path) else { return .applied(0) }
            prepare(path)
            let temp = url.deletingLastPathComponent()
                .appendingPathComponent(".lane-\(UUID().uuidString)")
            let fm = FileManager.default
            try? fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard (try? fm.createSymbolicLink(atPath: temp.path, withDestinationPath: target)) != nil
            else { return .applied(0) }
            if posixRename(temp.path, url.path) != 0 {
                try? fm.removeItem(at: temp)
                return .applied(0)
            }
            let digest = HydrangeaLaneKey.digest(Data(target.utf8))
            state.entries[path] = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count), digest: digest, target: target)
            touched[path] = digest
            return .applied(1)
        case .delete(let path):
            remove(path)
            return .applied(1)
        case .rename(let from, let to):
            guard let source = safeURL(from), let destination = safeURL(to),
                let entry = state.entries[from]
            else { return .applied(0) }
            prepare(from)
            prepare(to)
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard posixRename(source.path, destination.path) == 0 else { return .applied(0) }
            state.entries[from] = nil
            state.entries[to] = entry
            touched[from] = .some(nil)
            touched[to] = entry.digest
            prune(source.deletingLastPathComponent())
            return .applied(1)
        case .base(let commit):
            state.base = commit
            return .applied(0)
        case .nativeAppend(_, let relativePath, let offset, let bytes):
            guard let url = nativeURL(relativePath) else { return .applied(0) }
            let fm = FileManager.default
            try? fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let handle = try? FileHandle(forUpdating: url) else { return .applied(0) }
            defer { try? handle.close() }
            try? handle.truncate(atOffset: offset)
            try? handle.seek(toOffset: offset)
            try? handle.write(contentsOf: bytes)
            return .applied(0)
        case .nativeReset(_, let relativePath):
            if let url = nativeURL(relativePath) { try? FileManager.default.removeItem(at: url) }
            return .applied(0)
        }
    }

    /// Before a path changes: its pre-image into the journal, and, in a protected tree, a local
    /// version that is not what this replica last put there moved aside.
    private func prepare(_ path: String) {
        journal?.preserve(path, entry: state.entries[path], root: treeRoot)
        guard let backupRoot = options.backupRoot, let url = safeURL(path) else { return }
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: url.path) else { return }
        let seeded = state.seededPaths?.contains(path) == true
        let known = state.entries[path]
        var differs = seeded || known == nil
        if !differs, let known {
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                differs = (try? fm.destinationOfSymbolicLink(atPath: url.path)) != known.target
            } else if let data = fm.contents(atPath: url.path) {
                differs = HydrangeaLaneKey.digest(data) != known.digest
            }
        }
        guard differs else { return }
        let stamp = backupStamp ?? {
            let value = String(Int(Date().timeIntervalSince1970 * 1000))
            backupStamp = value
            return value
        }()
        let target = backupRoot.appendingPathComponent(stamp).appendingPathComponent(path)
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if (try? fm.copyItem(at: url, to: target)) != nil { backedUp.append(path) }
    }

    private func write(_ data: Data, to path: String, executable: Bool) -> Bool {
        guard let url = safeURL(path) else { return false }
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".lane-\(UUID().uuidString)")
        guard fm.createFile(
            atPath: temp.path, contents: data,
            attributes: [.posixPermissions: executable ? 0o755 : 0o644])
        else { return false }
        // A rename never leaves a half-written file at `path`, and replaces a symlink rather
        // than writing through it.
        guard posixRename(temp.path, url.path) == 0 else {
            try? fm.removeItem(at: temp)
            return false
        }
        return true
    }

    private func remove(_ path: String, prepared: Bool = false) {
        if !prepared { prepare(path) }
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        guard let url = safeURL(path) else { return }
        if FileManager.default.fileExists(atPath: url.path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
        {
            touched[path] = .some(nil)
        }
        try? FileManager.default.removeItem(at: url)
        prune(url.deletingLastPathComponent())
    }

    /// Removes directories a removal left empty, up to the lane root.
    private func prune(_ directory: URL) {
        let fm = FileManager.default
        var current = directory.standardizedFileURL
        let root = treeRoot.standardizedFileURL.path
        while current.path.hasPrefix(root + "/"),
            (try? fm.contentsOfDirectory(atPath: current.path))?.isEmpty == true
        {
            try? fm.removeItem(at: current)
            current = current.deletingLastPathComponent()
        }
    }

    /// A lane path as a file URL under the lane root; nil for anything that could escape it.
    func safeURL(_ path: String) -> URL? {
        Self.contained(path, in: treeRoot)
    }

    private func nativeURL(_ relativePath: String) -> URL? {
        Self.contained(relativePath, in: stateRoot.appendingPathComponent("native"))
    }

    static func contained(_ path: String, in root: URL) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, !path.hasPrefix("/"),
            !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0 == ".git" })
        else { return nil }
        return root.appendingPathComponent(path)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateRoot.appendingPathComponent("lane.json"), options: .atomic)
    }
}

/// `rename(2)`: atomic within one filesystem, and it replaces an existing destination (a file or
/// a symlink) rather than failing, which `FileManager.moveItem` would.
func posixRename(_ from: String, _ to: String) -> Int32 {
    #if canImport(Darwin)
    return Darwin.rename(from, to)
    #else
    return Glibc.rename(from, to)
    #endif
}
