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

    public init(
        laneOpSeq: UInt64, transcriptSeq: UInt64? = nil, stepIndex: Int? = nil,
        checkpoint: AgentStepCheckpoint? = nil, nativeCut: NativeCut? = nil
    ) {
        self.laneOpSeq = laneOpSeq
        self.transcriptSeq = transcriptSeq
        self.stepIndex = stepIndex
        self.checkpoint = checkpoint
        self.nativeCut = nativeCut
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
///
/// Wave 2 writes the lane into a plain directory; phase 5 (wave 3) makes it a git worktree.
public final class LaneReplica: @unchecked Sendable {
    public let treeRoot: URL
    public let stateRoot: URL
    public let cache: LaneChunkCache
    public private(set) var state: LaneReplicaState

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
    }

    private var pendingReset: PendingReset?
    private var pendingOps: [UInt64: LaneOp] = [:]
    private var pendingFences: [PendingFence] = []
    /// Resets completed since this replica was opened, and resumes that needed none, for the
    /// drills' "the first heal resumed by cursor, the second reset" checks.
    public private(set) var resetsCompleted = 0
    /// Every chunk this replica received in a frame, counted once per frame it rode in.
    public private(set) var chunksReceived = 0

    public init(subject: LaneSubject, treeRoot: URL, stateRoot: URL, cache: LaneChunkCache) {
        self.treeRoot = treeRoot
        self.stateRoot = stateRoot
        self.cache = cache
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
    }

    public var cursor: LaneCursor? { state.cursor }
    public var treeID: String { state.treeID }
    public var isResetting: Bool { pendingReset != nil }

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

    // MARK: - Frames

    public func receive(_ frame: LaneFrame, sealer: LaneSealer) -> LaneReceipt {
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
            pendingFences.append(PendingFence(
                accepted: LaneAcceptedCheckpoint(
                    laneOpSeq: laneOpSeq, transcriptSeq: frame.checkpointTranscriptSeq,
                    stepIndex: frame.checkpoint?.stepIndex ?? frame.nativeCut?.stepIndex,
                    checkpoint: frame.checkpoint, nativeCut: frame.nativeCut),
                treeID: batch?.treeID))
            progressed = true
        }
        if !progressed && batch == nil {
            receipt.keepalive = true
            return receipt
        }

        var missing = Set<String>()
        drain(&receipt, missing: &missing)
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
                checkpointStepIndex: state.checkpoint?.stepIndex,
                missingChunks: missing.sorted())
        }
        return receipt
    }

    private func drain(_ receipt: inout LaneReceipt, missing: inout Set<String>) {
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
        // Fences whose ops have all applied.
        while let fence = pendingFences.first, fence.accepted.laneOpSeq <= state.appliedOpSeq {
            pendingFences.removeFirst()
            if let expected = fence.treeID, fence.accepted.laneOpSeq == state.appliedOpSeq,
                expected != state.treeID
            {
                receipt.reattach = true
                receipt.resetRequired = true
                return
            }
            state.checkpoint = fence.accepted
            receipt.accepted = fence.accepted
        }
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
        pendingReset = nil
        resetsCompleted += 1
        receipt.filesWritten += written
        receipt.completedReset = true
        pendingOps = pendingOps.filter { $0.key > state.appliedOpSeq }
    }

    // MARK: - Apply

    private enum ApplyResult { case applied(Int), missing([String]) }

    private func apply(_ op: LaneOp) -> ApplyResult {
        switch op {
        case .write(let path, let executable, let size, let digest, let chunks):
            let entry = LaneEntry(
                kind: .file, executable: executable, size: size, digest: digest, chunks: chunks)
            guard let chunks else {
                remove(path)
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
            guard write(data, to: path, executable: executable) else { return .applied(0) }
            state.entries[path] = entry
            state.partialPaths.removeAll { $0 == path }
            return .applied(1)
        case .symlink(let path, let target):
            guard let url = safeURL(path) else { return .applied(0) }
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
            state.entries[path] = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count),
                digest: HydrangeaLaneKey.digest(Data(target.utf8)), target: target)
            return .applied(1)
        case .delete(let path):
            remove(path)
            return .applied(1)
        case .rename(let from, let to):
            guard let source = safeURL(from), let destination = safeURL(to),
                let entry = state.entries[from]
            else { return .applied(0) }
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard posixRename(source.path, destination.path) == 0 else { return .applied(0) }
            state.entries[from] = nil
            state.entries[to] = entry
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

    private func remove(_ path: String) {
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        guard let url = safeURL(path) else { return }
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
