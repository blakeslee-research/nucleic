import Foundation
import HydrangeaCore
import HydrangeaProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(os)
import os
#endif

private let laneReplicaLog = Logger(subsystem: "com.nucleic", category: "lanes")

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
    /// Operations a non-destructive replica (`LaneReplicaOptions.followerPolicy`) refused to
    /// execute: the lane's newest intent per path, pre-image untouched on disk. Nil when none (and
    /// always for a destructive replica), so such a replica's `lane.json` is unchanged.
    public var pendingReconcile: PendingReconcileLog?
    /// Paths whose bytes on disk the lane never wrote, which a non-destructive replica
    /// (`LaneReplicaOptions.followerPolicy`) parked rather than overwrote: a seeded file that
    /// differed at a reset, an overwrite refused as a local edit, a digest-only write onto a file
    /// the replica did not put there. `entries` keeps the pre-image the disk holds for them, so the
    /// unmodified-copy rule cannot tell them from the lane's own writes; this set can, and it holds
    /// until the lane writes the path (or finds nothing there), or the disk is seen to hold the
    /// lane's newest intended version. Nil when empty (and always for a destructive replica), so
    /// such a replica's `lane.json` is unchanged.
    public var unwrittenPaths: [String]?
    /// The apply the lane is stopped at (D6): its pre-image could not be backed up, or the change
    /// itself failed. Nil when nothing is blocked, so a healthy replica's `lane.json` is unchanged.
    public var blocked: LaneApplyBlock?

    public init(subject: LaneSubject) {
        self.subject = subject
        appliedOpSeq = 0
        partialPaths = []
        entries = [:]
    }

    public var cursor: LaneCursor? { epoch.map { LaneCursor(epoch: $0, opSeq: appliedOpSeq) } }
    public var treeID: String { LaneEntry.treeID(entries) }
    /// Why each partial path is held by digest only: "unavailable" (the owner could not read it)
    /// or "oversized" (over the owner's size limit). Derived from `entries`, never stored.
    public var partialReasons: [String: String] {
        Dictionary(uniqueKeysWithValues: partialPaths.map { path in
            (path, entries[path].map(LaneReplica.partialReason) ?? "oversized")
        })
    }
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
    /// Paths an adopting replica (`LaneReplicaOptions.parkRoot`) left as they were, the lane's
    /// version set aside instead of written.
    public var parked: [LaneParked] = []
    /// Operations a non-destructive replica (`LaneReplicaOptions.followerPolicy`) held back in
    /// this frame instead of deleting or overwriting a local file.
    public var reconciles: [PendingReconcile] = []
    /// The apply this frame stopped at (D6): the lane holds its cursor before it and retries it
    /// with every frame. Nil when the frame left nothing blocked.
    public var blocked: LaneApplyBlock?
    /// Whether `blocked` is new with this frame (a different path or op than the last block).
    public var blockChanged = false
    /// A block this frame cleared: the apply went through.
    public var unblocked: LaneApplyBlock?
    /// Paths this frame took by digest only (D13), with the reason ("oversized", "unavailable"):
    /// the tree kept whatever it had there.
    public var partial: [String: String] = [:]
    /// B9 W2: the chunks this frame put in the shared cache, which another lane may be waiting
    /// for (`LaneReplica.resume(landed:)`).
    public var landedChunks: Set<String> = []
    /// B9 W2: the verified listing sits on a base the follower declared (`LaneResetSeed.base`),
    /// or the lane, no reset completed in yet, declared one (`LaneReplica.seedBase`): the caller
    /// fills what its own git holds (`LaneGitSeeder`, `LaneReplica.ingestLocalSeed`), then ends
    /// it (`LaneReplica.finishLocalSeed`, or `cancelLocalSeed` if it never will). No ack goes for
    /// the reset until then.
    public var localSeed: LaneLocalSeedRequest?
}

/// What a listing given to `LaneReplica.reseed` (or `survey`) stands for (B9 W4).
public enum LaneReseedOrigin: Sendable, Equatable {
    /// What the lane itself put in this tree: its own entries, or the owner's listing of the same
    /// lane. A path whose disk version is the listing's, and which the replica already held as
    /// its own write, stays its own.
    case lane
    /// What was read off the disk, or another lane's: a tree the node is adopting (a tombstoned
    /// worktree of the same session). Every path is taken as a local version (`seededPaths`), so
    /// the first reset backs up whatever it changes.
    case disk
}

/// What `LaneReplica.reseed` (or `survey`, which changes nothing) found, path by path, every list
/// sorted (B9 W4). Only paths in the listing, the replica's entries, or the `paths` asked about
/// are looked at: the tree is never walked, so a local file the lane never knew of is not listed
/// unless it was asked about.
public struct LaneReseedReport: Sendable, Equatable {
    /// The disk holds the listing's version: its entry is the listing's. A path the replica did
    /// not write itself (unknown before, read off the disk, or `.disk` origin) is in
    /// `seededPaths`, so a later change backs it up. Includes digest-only listing entries (D13),
    /// whose bytes the lane never writes.
    public var adopted: [String] = []
    /// The disk holds something the lane did not put there (a local edit, a directory or a
    /// special file, a file too large or unreadable to compare). Left exactly as it is, and
    /// dropped from the entries, so no reset, op or fence takes it as the lane's: the next write
    /// backs it up (`backupRoot`), keeps it and sets the lane's aside (`parkRoot`), or holds it as
    /// pending (`.nonDestructive`, which also gets a pending record and marks it unwritten).
    public var parked: [String] = []
    /// The listing names it and nothing is on disk: dropped from the entries, so the next reset
    /// writes it.
    public var missing: [String] = []
    /// The listing no longer names it, and the disk still holds the lane's own write of it: its
    /// old entry stays, so the next reset removes it as the lane's.
    public var stale: [String] = []
    /// `reseed(keepingCursor: true)` kept the cursor: nothing was parked or missing.
    public var cursorKept = false
    /// The replica's next reset cannot overwrite a parked path without keeping it
    /// (`backupRoot`, `parkRoot` or `.nonDestructive`). False: a caller must not reseed a tree
    /// holding parked paths into it (the reset would replace them with no pre-image).
    public var protected = false

    public init() {}

    /// Nothing parked and nothing missing: the tree holds exactly the listing's paths.
    public var isClean: Bool { parked.isEmpty && missing.isEmpty }
}

/// What a verified reset lacks that the follower's own checkout may hold (B9 W2,
/// `LaneReceipt.localSeed`): the listed files whose chunks the cache lacks, by path, and the
/// commit to read them at. `token` names the reset it was asked for.
public struct LaneLocalSeedRequest: Sendable, Equatable {
    public var base: String
    public var entries: [String: LaneEntry]
    public var token: UInt64
}

/// One blob of a base commit's tree that may fill a seeded reset's files (B9 W2): its object ID,
/// its size, and the listed paths holding a file of that size there.
public struct LaneGitBlob: Sendable, Equatable {
    public var oid: String
    public var size: UInt64
    public var paths: [String]
}

/// Reads what a seeded reset can take from the follower's own checkout rather than the owner (B9
/// W2, `LaneResetSeed.base`): `blobs` finds the regular files of the base commit's tree at a listed
/// path and of the listed size (one `git ls-tree -r -l -z`), and `export` writes a batch of them
/// with `git cat-file --batch` to a file beside the lane's state, so no blob is held in memory
/// until `LaneReplica.ingestLocalSeed` reads, verifies and cuts it, one at a time.
public enum LaneGitSeeder {
    /// About how many blob bytes one `export` writes: the rest go in later batches.
    public static let batchBytes: UInt64 = 32 * 1024 * 1024
    /// The largest blob a fill reads (whole, to check its digest); a larger file is the owner's
    /// to send.
    public static let maxBlobBytes: UInt64 = 64 * 1024 * 1024
    static let listTimeout: TimeInterval = 60
    static let exportTimeout: TimeInterval = 120
    /// Git's environment for these reads: a partial clone never fetches a blob it lacks from its
    /// remote; what the checkout does not hold is the owner's to send.
    static let environment = ["GIT_NO_LAZY_FETCH": "1"]

    /// Whether `base` is a full object ID (40 or 64 hex digits), so `ls-tree` never reads it as
    /// an option or a revision expression.
    static func isObjectID(_ base: String) -> Bool {
        (base.utf8.count == 40 || base.utf8.count == 64) && base.utf8.allSatisfy {
            (0x30...0x39).contains($0) || (0x61...0x66).contains($0) || (0x41...0x46).contains($0)
        }
    }

    /// The base commit's blobs that may fill `request`'s files, in tree order; none when the
    /// checkout lacks the commit or git failed.
    public static func blobs(
        for request: LaneLocalSeedRequest, repo: String, git: GitRunner = GitRunner()
    ) async -> [LaneGitBlob] {
        guard !request.entries.isEmpty, isObjectID(request.base),
            let result = try? await git.run(
                ["ls-tree", "-r", "-l", "-z", request.base + "^{tree}"], in: repo,
                env: environment, timeout: listTimeout),
            result.ok
        else { return [] }
        var found: [String: LaneGitBlob] = [:]
        var order: [String] = []
        for record in result.stdout.split(separator: "\0") {
            // `<mode> <type> <object> <size>\t<path>`, the size padded with spaces.
            guard let tab = record.firstIndex(of: "\t") else { continue }
            let path = String(record[record.index(after: tab)...])
            guard let entry = request.entries[path], entry.kind == .file, entry.chunks != nil
            else { continue }
            let fields = record[..<tab].split(separator: " ")
            guard fields.count == 4, fields[0] == "100644" || fields[0] == "100755",
                fields[1] == "blob", let size = UInt64(fields[3]), size == entry.size,
                size <= maxBlobBytes
            else { continue }
            let oid = String(fields[2])
            if found[oid] == nil {
                order.append(oid)
                found[oid] = LaneGitBlob(oid: oid, size: size, paths: [])
            }
            found[oid]?.paths.append(path)
        }
        return order.compactMap { found[$0] }
    }

    /// `blobs` in runs of about `batchBytes` each, in order.
    public static func batches(_ blobs: [LaneGitBlob]) -> [[LaneGitBlob]] {
        var runs: [[LaneGitBlob]] = []
        var bytes: UInt64 = 0
        for blob in blobs {
            if runs.isEmpty || (bytes + blob.size > batchBytes && !runs[runs.count - 1].isEmpty) {
                runs.append([])
                bytes = 0
            }
            runs[runs.count - 1].append(blob)
            bytes += blob.size
        }
        return runs
    }

    /// Where batch `index` of the fill under `token` goes: beside the lane's state.
    public static func batchFile(in stateRoot: URL, token: UInt64, index: Int) -> URL {
        stateRoot.appendingPathComponent("git-seed-\(token)-\(index).blobs")
    }

    /// Removes the batch files (and their object lists) a run that stopped mid-fill left in
    /// `stateRoot`; `LaneReplica` does at open.
    static func sweep(_ stateRoot: URL) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: stateRoot.path)) ?? []
        where name.hasPrefix("git-seed-")
            && (name.hasSuffix(".blobs") || name.hasSuffix(".blobs.in"))
        {
            try? fm.removeItem(at: stateRoot.appendingPathComponent(name))
        }
    }

    /// Writes `blobs` as `git cat-file --batch` prints them to `file`. False when git failed, and
    /// then no file is left.
    public static func export(
        _ blobs: [LaneGitBlob], repo: String, to file: URL, git: GitRunner = GitRunner()
    ) async -> Bool {
        let fm = FileManager.default
        let input = file.appendingPathExtension("in")
        defer { try? fm.removeItem(at: input) }
        try? fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let list = blobs.map(\.oid).joined(separator: "\n") + "\n"
        guard (try? Data(list.utf8).write(to: input)) != nil,
            let result = try? await git.runRedirected(
                ["cat-file", "--batch"], in: repo, env: environment, stdinFile: input,
                stdoutFile: file, timeout: exportTimeout),
            result.ok
        else {
            try? fm.removeItem(at: file)
            return false
        }
        return true
    }
}

/// Reads `git cat-file --batch` output one object at a time, never more than one object's bytes
/// held.
private struct LaneGitBatchReader {
    private let handle: FileHandle
    private var buffer = Data()
    private var start = 0

    init(_ handle: FileHandle) { self.handle = handle }

    /// The next object's ID and bytes (nil bytes: git found no such object); nil at the end, or
    /// where the output is not what git writes.
    mutating func next() -> (oid: String, data: Data?)? {
        guard let line = line() else { return nil }
        let fields = line.split(separator: " ")
        guard let oid = fields.first.map(String.init) else { return nil }
        if fields.count == 2, fields[1] == "missing" { return (oid, nil) }
        guard fields.count == 3, let size = Int(fields[2]), size >= 0, let data = take(size),
            take(1) == Data([0x0A])
        else { return nil }
        return (oid, data)
    }

    /// Up to the next newline, which it consumes.
    private mutating func line() -> String? {
        var scanned = start
        while true {
            if let newline = buffer[scanned..<buffer.count].firstIndex(of: 0x0A) {
                defer { start = newline + 1 }
                return String(decoding: buffer[start..<newline], as: UTF8.self)
            }
            scanned = buffer.count - start
            guard load() else { return nil }
            scanned += start
        }
    }

    private mutating func take(_ count: Int) -> Data? {
        var data = Data()
        data.reserveCapacity(count)
        let held = min(count, buffer.count - start)
        if held > 0 {
            data.append(buffer.subdata(in: start..<(start + held)))
            start += held
        }
        while data.count < count {
            guard let more = try? handle.read(upToCount: count - data.count), !more.isEmpty else {
                return nil
            }
            data.append(more)
        }
        return data
    }

    /// Reads on, after dropping what was consumed; false at the end of the file.
    private mutating func load() -> Bool {
        if start > 0 {
            buffer = start < buffer.count ? buffer.subdata(in: start..<buffer.count) : Data()
            start = 0
        }
        guard let more = try? handle.read(upToCount: 64 * 1024), !more.isEmpty else { return false }
        buffer.append(more)
        return true
    }
}

/// One path an adopting replica did not write (C5 P8, B5 §10): the tree's own version differed both
/// from what the replica last knew there and from what the lane put there, so it stayed, and the
/// lane's version was adopted as the baseline and set aside.
public struct LaneParked: Sendable, Equatable {
    public var path: String
    /// What the lane put at the path; nil when the lane removed it.
    public var entry: LaneEntry?
    /// The op (or the reset's position) that carried it.
    public var opSeq: UInt64
    /// Where the lane's version was set aside, relative to `parkRoot` (`<stamp>/<path>`); nil when
    /// there was nothing to keep (a removal, or a path held by digest only).
    public var aside: String?

    public init(path: String, entry: LaneEntry?, opSeq: UInt64, aside: String? = nil) {
        self.path = path
        self.entry = entry
        self.opSeq = opSeq
        self.aside = aside
    }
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
    /// Adopt-as-baseline (C5 P8; nil, the default, is off): the replica writes into a tree its
    /// owner edits too and never overwrites, removes or renames over the tree's own version of a
    /// path when that version is neither what the replica last knew there (its baseline) nor what
    /// the lane puts there now. Such a path is *parked*: the tree keeps its version, the lane's
    /// entry becomes the baseline as if applied (the cursor moves on), and the lane's version is
    /// set aside under `<parkRoot>/<stamp>/<path>`. A reset is adopted the same way, path by path,
    /// so a first reset writes only what the lane changed against the baseline. The caller sets the
    /// baseline (`adoptBaseline`) to its own last published state, which makes the comparison
    /// three-way. Parking takes precedence over `backupRoot` for the paths it parks.
    public var parkRoot: URL?
    /// What the replica may do to a file already on its disk (`LaneFollowerPolicy`). The default
    /// keeps every caller's behaviour; a root-lane follower is opened `.nonDestructive` (D4-D6
    /// pause, 2026-10-25): it still receives and stages the lane, and still writes paths that do
    /// not exist locally, but a delete or an overwrite of an existing path is parked as
    /// ``PendingReconcile`` instead. Not combined with `parkRoot`, which has its own conflict rule.
    ///
    /// The applied marker under `.nonDestructive`: a parked op *is consumed* (`appliedOpSeq`
    /// moves past it, so the owner's ring trims and no cursor resume replays it), `entries` keeps
    /// the pre-image the disk still holds, and the lane's intent lives only in the pending set. A
    /// later op on the same path is judged against the disk again and either applies (the path
    /// is free) or replaces the pending record. A completed reset recomputes the whole set from
    /// its listing and the disk. Nothing re-executes a parked op by itself: that takes a reset on
    /// a replica opened `.destructive` (opening a replica `.destructive` over a persisted pending
    /// set drops its epoch so that reset happens).
    public var followerPolicy: LaneFollowerPolicy
    /// The replica keeps no native resume file (a B9 session worktree mirror, which the owner
    /// sends native ops hollow): a `nativeAppend` or `nativeReset` applies nothing and only moves
    /// the cursor past its opSeq, and a fence never waits for native bytes.
    public var ignoresNativeOps: Bool

    public init(
        journal: Bool = false, backupRoot: URL? = nil, parkRoot: URL? = nil,
        followerPolicy: LaneFollowerPolicy = .destructive, ignoresNativeOps: Bool = false
    ) {
        self.journal = journal
        self.backupRoot = backupRoot
        self.parkRoot = parkRoot
        self.followerPolicy = followerPolicy
        self.ignoresNativeOps = ignoresNativeOps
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
        /// Part indexes received, the index that carried `last`, and every tree ID the parts
        /// named: the reset is only trusted when these prove the listing arrived whole.
        var seenParts: Set<Int> = []
        var lastPart: Int?
        var partTreeIDs: Set<String> = []
        /// B9 W2: a listing-only reset (`LaneResetSeed.tree`) took this lane's own tree for its
        /// listing.
        var ownTreeAdopted = false
        /// B9 W2: the fill from the follower's own git a `.base` reset asked for, under `seedToken`.
        var localSeed: LocalSeed = .notAsked
        var seedToken: UInt64 = 0

        enum LocalSeed { case notAsked, reading, done }

        /// No listing travelled: the follower's own tree stands for it (B9 W2). The one seed that
        /// may leave a listing out, since a follower that does not know it refuses the empty
        /// listing (its ID is not the manifest's): every future seed must carry a complete
        /// listing, which such a follower takes as a full reset and would otherwise remove what
        /// it left out.
        var listingOnly: Bool { reset.seed?.effective == .tree }

        /// Whether the parts form `0...lastPart` and the assembled tree is the one the owner
        /// declared (`reset.manifestID`, which the parts' tree ID must repeat).
        var verified: Bool {
            guard let lastPart, lastPart >= 0, seenParts == Set(0...lastPart),
                partTreeIDs.count == 1, partTreeIDs.first == reset.manifestID
            else { return false }
            return LaneEntry.treeID(entries) == reset.manifestID
        }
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
    /// Resets dropped because the assembled listing was incomplete, duplicated or forged.
    public private(set) var resetsRejected = 0
    /// Every chunk this replica received in a frame, counted once per frame it rode in.
    public private(set) var chunksReceived = 0
    /// Told, just before a reset's second phase changes the tree, every path (relative to
    /// `treeRoot`) it will remove or write, so a tree watch can drop the events those writes cause
    /// (canary 1037: a 736-root reset read as a storm of external changes).
    public var announcesWrites: (@Sendable (_ paths: [String]) -> Void)?
    /// Canary 1039: whether `announcesWrites` is told the paths of ordinary ops too (a write,
    /// symlink, removal or rename after a cursor resume), once per drain just before they apply,
    /// not only a reset's. Off for a lane whose writes a capture of the same tree must see (a
    /// lease's write-back into its owner's worktree).
    public var announcesAppliedOps = false
    /// The name every temporary entry an apply writes beside a path starts with (`writeFile`, a
    /// symlink's, a parked copy's), then renamed into place: what a tree watch takes as the
    /// replica's own alongside the announced paths
    /// (`HydrangeaTreeWatchRegistry.expectSelfWrites`'s `temporaryPrefix`).
    public static let temporaryPrefix = ".lane-"
    private var touched: [String: String?] = [:]
    private var backedUp: [String] = []
    /// Paths taken by digest only since the frame began (`LaneReceipt.partial`).
    private var partialNoted: [String: String] = [:]
    /// The pre-images a reset's first phase verified, consumed by its second (nil outside one).
    private var resetPrepared: [String: LanePrepared]?
    /// Backups made for an apply that then blocked, so a retry of the same, unchanged file does
    /// not copy it again; dropped once the block clears.
    private var retainedBackups: [String: LaneBackupRecord] = [:]
    /// Operator discards of paths a blocked reset could not change: the reset completes with
    /// them held as pending reconcile instead.
    private var discardedResetPaths: Set<String> = []
    /// The file system calls an apply makes and LaneBackup's copies go through (a fault seam).
    let fileSystem: any LaneFileSystem
    /// A local file over this is "different" without being hashed, and backed up.
    var maxDigestBytes: UInt64 = LaneCapturer.defaultMaxFileBytes
    /// A reset that stopped in its second phase, found at open (`apply-intent.json`); the replica
    /// dropped its epoch so the next attach resets, and every pre-image it changed is under the
    /// named backups.
    public private(set) var recoveredIntent: LaneApplyIntent?
    private var parked: [LaneParked] = []
    private var parkStamp: String?
    /// Operations held back since the frame began (`LaneReceipt.reconciles`).
    private var newlyPending: [PendingReconcile] = []
    /// The op (or reset position) being applied, for `LaneParked.opSeq`.
    private var applyingOpSeq: UInt64 = 0

    // B9 W2: the seeded first reset and cross-lane chunk references.

    /// How long a lane waits for a chunk the owner said another lane carries
    /// (`LaneBatch.chunkRefs`) before it asks for it itself: each chunk on its own clock, from
    /// the reference that named it, however many others land meanwhile.
    public static let chunkRefWait: TimeInterval = 60
    /// The least a `.base` reset must lack (the listed sizes of the files it needs) before its
    /// own git is asked: one frame from the owner is quicker than starting git for less.
    public static let localSeedMinimumBytes: UInt64 = 64 * 1024
    /// The commit this lane's attach declared (`LaneFollowRequest.localBase`; the node sets it).
    /// A lane no reset completed in yet fills from it what the follower's own git holds, whether
    /// or not the owner marked the reset `LaneResetSeed.base` (its base moved on since, say): the
    /// fill keeps only blobs whose digest is the listed file's, so another base only fills less.
    /// A standby rarely gains: a fresh one declares no base (only a mirror looks up its branch's
    /// commit), and a lane that completed a reset lacks what its owner changed since, which no
    /// older commit holds; that lane fills only from a `.base` reset.
    public var seedBase: String?
    /// The clock that wait runs on; the node's.
    public var now: @Sendable () -> Date = { Date() }
    /// Whether this lane's attach asked for chunk references (`LaneFollowRequest.chunkRefs`, the
    /// node's choice per lane). Off, a reference is a chunk it lacks, asked for at once: nothing
    /// waits, so nothing drains outside a frame (a lease lane's applies have checks only a frame
    /// runs). Turned off, what it waited for is asked for at its next drain.
    public var takesChunkRefs = true {
        didSet { if !takesChunkRefs { awaitedRefs.removeAll() } }
    }
    /// Chunks another lane carries to this host, each waited for in the shared cache until its
    /// deadline.
    private var awaitedRefs: [String: Date] = [:]
    /// A whole, verified listing waits on chunks this host brings itself (another lane, its own
    /// git): its ack waits too, since one naming no chunk would tell the owner it applied.
    private var holdResetAck = false
    /// The frame an ack outside a frame (`resume`, `finishLocalSeed`) names.
    private var lastFrameSeq: UInt64 = 0
    private var nextSeedToken: UInt64 = 0
    private var seedFilled = 0
    /// The chunks the fill under way put in the shared cache, which other lanes may wait for.
    private var seedLanded = Set<String>()
    /// The owner's listing-only reset did not verify against this lane's tree, or the lane opened
    /// over a reset stopped half-way: it declares no tree until a reset completes.
    private var declinesTree = false
    /// Listing-only resets completed from this lane's own tree, resets whose chunks its own git
    /// filled in part, and the chunks and bytes it filled so.
    public private(set) var seededListingOnly = 0
    public private(set) var seededFromGit = 0
    public private(set) var chunksSeeded = 0
    public private(set) var bytesSeeded = 0
    /// Chunk references the owner sent, those that landed through another lane (or were here), and
    /// those this lane asked for itself: its wait ran out, or the chunk was not here when an acked
    /// reference (`LaneBatch.ackedRefs`) or a lane taking none (`takesChunkRefs`) named it.
    public private(set) var chunkRefsReceived = 0
    public private(set) var chunkRefsResolved = 0
    public private(set) var chunkRefsExpired = 0

    public init(
        subject: LaneSubject, treeRoot: URL, stateRoot: URL, cache: LaneChunkCache,
        options: LaneReplicaOptions = LaneReplicaOptions(),
        fileSystem: any LaneFileSystem = LiveLaneFileSystem()
    ) {
        self.treeRoot = treeRoot
        self.stateRoot = stateRoot
        self.cache = cache
        self.options = options
        self.fileSystem = fileSystem
        let fm = FileManager.default
        try? fm.createDirectory(at: treeRoot, withIntermediateDirectories: true)
        try? fm.createDirectory(at: stateRoot, withIntermediateDirectories: true)
        // B9 W2: a git fill a run stopped in the middle of left its batch files.
        LaneGitSeeder.sweep(stateRoot)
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
        if options.followerPolicy == .destructive, state.pendingReconcile != nil {
            // Parked ops were consumed from the stream: only a reset puts them right.
            state.pendingReconcile = nil
            state.epoch = nil
        }
        if options.followerPolicy == .destructive { state.unwrittenPaths = nil }
        let intentURL = stateRoot.appendingPathComponent(Self.intentName)
        if let data = try? Data(contentsOf: intentURL) {
            // A reset stopped between its first change and its end: lane.json still describes the
            // tree before it, so only a fresh reset says what is there now.
            let intent = try? JSONDecoder().decode(LaneApplyIntent.self, from: data)
            recoveredIntent = intent
            state.epoch = nil
            // B9 W2: and lane.json is not the tree on disk, so it is never declared as one.
            declinesTree = true
            laneReplicaLog.warning(
                "LANEAPPLY \(treeRoot.path, privacy: .public): a reset stopped half-way (epoch \(intent?.epoch ?? 0, privacy: .public), op \(intent?.opSeq ?? 0, privacy: .public)); resetting again. Pre-images in \(intent?.backups.joined(separator: ", ") ?? "?", privacy: .public)")
            persist()
            try? fm.removeItem(at: intentURL)
        }
    }

    static let intentName = "apply-intent.json"

    public var cursor: LaneCursor? { state.cursor }
    public var treeID: String { state.treeID }
    public var isResetting: Bool { pendingReset != nil }
    /// What this replica holds back (nothing for a destructive one).
    public var pendingReconcileStatus: PendingReconcileStatus {
        state.pendingReconcile?.status ?? PendingReconcileStatus()
    }
    /// The detailed pending records, by path.
    public var pendingReconciles: [PendingReconcile] {
        (state.pendingReconcile?.records.values).map { $0.sorted { $0.path < $1.path } } ?? []
    }
    /// Whether the lane needs its tree read from disk before the first reset (`seed(_:)`).
    public var needsSeed: Bool { state.epoch == nil && state.entries.isEmpty }

    /// B9 W2: the tree this lane holds, for its attach to declare (`LaneFollowRequest.localTreeID`):
    /// nil when it holds none, holds parked ops or a blocked apply, lacks the bytes of a path it
    /// holds by digest only (`holdsPartialBytes`), or declines to (a listing-only reset did not
    /// verify against it, or it opened over a reset stopped half-way) until a reset completes.
    public var localTreeID: String? {
        guard !declinesTree, !state.entries.isEmpty, state.pendingReconcile == nil,
            state.blocked == nil, holdsPartialBytes
        else { return nil }
        return state.treeID
    }

    /// B9 W2: whether the tree holds the bytes of every path it holds by digest only (D13) that
    /// the owner could send. The tree ID leaves chunk lists out, so a path taken digest-only (the
    /// owner could not read it then) with nothing here has the ID of one written: a listing-only
    /// reset would keep it missing for good, where a full one brings its chunks once the owner
    /// reads it again. A placeholder for a file the owner never read, or one over its size limit,
    /// never travels either way. Read from disk: a file of the listed size is hashed, and such
    /// paths are few.
    private var holdsPartialBytes: Bool {
        state.partialPaths.allSatisfy { path in
            guard let entry = state.entries[path], entry.kind == .file, entry.chunks == nil,
                !entry.isUnavailable, entry.size <= LaneCapturer.defaultMaxFileBytes,
                let url = safeURL(path)
            else { return true }
            return Self.isUnmodified(url, known: entry, seeded: false)
        }
    }

    /// B9 W2: the commit this lane's tree sits on, for its attach to declare
    /// (`LaneFollowRequest.localBase`).
    public var localBase: String? { state.base }

    /// B9 W2: whether this lane waits for chunks another lane carries (`LaneBatch.chunkRefs`).
    public var isAwaitingChunks: Bool { !awaitedRefs.isEmpty }

    /// Forgets the epoch so the next attach asks for a reset (the files stay: a reset into an
    /// equal tree rewrites nothing).
    public func dropCursor() {
        state.epoch = nil
        pendingOps.removeAll()
        pendingFences.removeAll()
        pendingReset = nil
        awaitedRefs.removeAll()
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

    /// Adopt-as-baseline: takes `changes` as what the tree holds from the replica's point of view
    /// (nil: the path is not there), without touching the tree. With `replacing`, the baseline is
    /// exactly `changes`' entries (before a reset: the caller's whole published state). The
    /// cursor does not move.
    public func adoptBaseline(_ changes: [String: LaneEntry?], replacing: Bool = false) {
        guard replacing || !changes.isEmpty else { return }
        if replacing {
            state.entries = changes.compactMapValues { $0 }
            state.seededPaths = nil
        } else {
            for (path, entry) in changes { state.entries[path] = entry }
        }
        state.partialPaths = state.entries.filter { $0.value.kind == .file && $0.value.chunks == nil }
            .keys.sorted()
        persist()
    }

    // MARK: - Re-seed (B9 W4)

    /// What `reseed` would do, changing nothing: for T3's "is this tree exactly the lane's"
    /// (`isClean`) before a transfer lands on it.
    public func survey(
        _ listing: [String: LaneEntry], paths: Set<String>? = nil, origin: LaneReseedOrigin = .lane
    ) -> LaneReseedReport {
        reseedPlan(listing, paths: paths, origin: origin).report
    }

    /// Re-derives the lane's entries from the disk and `listing`, touching no file: a tree that was
    /// a mirror becomes a standby's baseline (or back), or a tree the node adopts becomes a lane's,
    /// with nothing copied (plan §3.1). Unlike `adoptBaseline(replacing:)`, which takes the listing
    /// as the tree and so lets the next reset overwrite local versions with no pre-image, every
    /// path whose disk version is not the lane's own is parked: left as it is and dropped from the
    /// entries (`LaneReseedReport.parked`), so the next write keeps it by the replica's own rule.
    /// A path the listing names and the disk lacks is dropped too (`missing`), so the next reset
    /// writes it. `paths` limits the paths looked at (the drift sweep's, a switch's drifted ones);
    /// nil looks at every path of `listing` and of the entries. Paths out of scope keep their
    /// entries. `origin` says whether matching paths are the lane's own (`.lane`) or local
    /// versions (`.disk`). The cursor goes (the next attach asks for a reset), unless
    /// `keepingCursor` and the result is clean, when the tree is exactly what the cursor says.
    /// A `.nonDestructive` replica records each parked path the listing names as pending
    /// (`localEdit`) and keeps it unwritten; a destructive one keeps none (`pendingReconcile` stays
    /// nil). `seededPaths` holds the adopted paths the replica did not write.
    @discardableResult
    public func reseed(
        _ listing: [String: LaneEntry], paths: Set<String>? = nil,
        origin: LaneReseedOrigin = .lane, keepingCursor: Bool = false
    ) -> LaneReseedReport {
        var plan = reseedPlan(listing, paths: paths, origin: origin)
        for (path, entry) in plan.entries { state.entries[path] = entry }
        for path in plan.dropped { state.entries[path] = nil }
        var seeded = Set(state.seededPaths ?? [])
        seeded.subtract(plan.unseeded)
        seeded.formUnion(plan.seeded)
        seeded = seeded.filter { state.entries[$0] != nil }
        state.seededPaths = seeded.isEmpty ? nil : seeded.sorted()
        for path in plan.resolved { resolvePending(path) }
        if options.followerPolicy == .nonDestructive {
            applyingOpSeq = state.appliedOpSeq
            for path in plan.report.parked {
                guard let entry = listing[path] else { continue }
                hold(
                    path, .overwrite, intended: entry.digest,
                    reason: "reseed found a local version the lane did not write; local copy kept",
                    cause: .localEdit)
            }
        }
        state.partialPaths = state.entries.filter { $0.value.kind == .file && $0.value.chunks == nil }
            .keys.sorted()
        if keepingCursor, plan.report.isClean {
            plan.report.cursorKept = true
            persist()
        } else {
            // `dropCursor` persists.
            dropCursor()
        }
        return plan.report
    }

    private struct ReseedPlan {
        var report = LaneReseedReport()
        var entries: [String: LaneEntry] = [:]
        var dropped: Set<String> = []
        var seeded: Set<String> = []
        var unseeded: Set<String> = []
        var resolved: Set<String> = []
    }

    /// What is at a path, as far as a re-seed compares it with an entry.
    private enum DiskVersion: Equatable {
        case absent
        /// A regular file; `digest` nil when it was too large or could not be read.
        case file(size: UInt64, executable: Bool, digest: String?)
        case symlink(target: String)
        /// A directory, a special file, a dataless file, or a path that could not be looked at.
        case foreign

        func matches(_ entry: LaneEntry?) -> Bool {
            guard let entry else { return self == .absent }
            switch self {
            case .file(let size, let executable, let digest):
                return entry.kind == .file && entry.size == size && entry.executable == executable
                    && digest != nil && digest == entry.digest
            case .symlink(let target):
                guard entry.kind == .symlink else { return false }
                if let known = entry.target { return known == target }
                return HydrangeaLaneKey.digest(Data(target.utf8)) == entry.digest
            case .absent, .foreign:
                return false
            }
        }
    }

    private func diskVersion(_ path: String, comparingTo entries: [LaneEntry?]) -> DiskVersion {
        guard let url = safeURL(path) else { return .foreign }
        let status: LaneFileStatus
        do {
            status = try fileSystem.lstat(url.path)
        } catch let failure as LaneFileError where failure.code == ENOENT || failure.code == ENOTDIR {
            return .absent
        } catch {
            return .foreign
        }
        switch status.kind {
        case .directory, .other: return .foreign
        case .symlink:
            guard let target = try? fileSystem.readlink(url.path) else { return .foreign }
            return .symlink(target: target)
        case .regular:
            guard !status.dataless else { return .foreign }
            let executable = status.permissions & 0o111 != 0
            // Hashed only when some entry it is compared with could match it.
            let worthHashing = entries.contains {
                guard let entry = $0 else { return false }
                return entry.kind == .file && entry.size == status.size
                    && entry.executable == executable
            }
            guard worthHashing, status.size <= maxDigestBytes else {
                return .file(size: status.size, executable: executable, digest: nil)
            }
            let digest = try? LaneBackup.digest(of: url.path, fileSystem: fileSystem)
            return .file(size: status.size, executable: executable, digest: digest)
        }
    }

    private func reseedPlan(
        _ listing: [String: LaneEntry], paths: Set<String>?, origin: LaneReseedOrigin
    ) -> ReseedPlan {
        var plan = ReseedPlan()
        plan.report.protected = options.backupRoot != nil || options.parkRoot != nil
            || options.followerPolicy == .nonDestructive
        let scope = paths ?? Set(listing.keys).union(state.entries.keys)
        for path in scope.sorted() {
            let listed = listing[path]
            let known = state.entries[path]
            if let listed, listed.kind == .file, listed.chunks == nil {
                // Digest-only (D13): the lane never writes these bytes, whatever the disk holds.
                plan.entries[path] = listed
                plan.report.adopted.append(path)
                continue
            }
            let disk = diskVersion(path, comparingTo: [listed, known])
            if disk == .absent {
                plan.dropped.insert(path)
                plan.unseeded.insert(path)
                plan.resolved.insert(path)
                if listed != nil { plan.report.missing.append(path) }
                continue
            }
            let ownWrite = origin == .lane && known != nil && !seededPath(path) && !isUnwritten(path)
            if let listed, disk.matches(listed) {
                plan.entries[path] = listed
                if ownWrite, known?.sameContent(as: listed) == true {
                    plan.unseeded.insert(path)
                } else {
                    plan.seeded.insert(path)
                }
                plan.resolved.insert(path)
                plan.report.adopted.append(path)
                continue
            }
            if listed == nil, ownWrite, disk.matches(known) {
                plan.report.stale.append(path)
                continue
            }
            plan.dropped.insert(path)
            plan.unseeded.insert(path)
            plan.report.parked.append(path)
        }
        return plan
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
        parked.removeAll()
        newlyPending.removeAll()
        partialNoted.removeAll()
        var receipt = handle(frame, sealer: sealer, ready: ready)
        receipt.touched = touched
        receipt.backedUp = backedUp
        receipt.parked = parked
        receipt.reconciles = newlyPending
        receipt.partial = partialNoted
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
            // B9 W2: what the last stream said another lane carries is asked for afresh.
            awaitedRefs.removeAll()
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
        lastFrameSeq = frame.frameSeq
        if let batch {
            for (id, bytes) in batch.chunks {
                cache.put(id, bytes)
                chunksReceived += 1
            }
            receipt.landedChunks = Set(batch.chunks.keys)
            if !batch.chunkRefs.isEmpty || !batch.ackedRefs.isEmpty {
                // B9 W2: chunks another lane carries to this host, each waited for in the shared
                // cache for `chunkRefWait`. One the host acked lately is taken from the cache, or
                // asked for at once, as is any on a lane that takes no references: nothing more
                // is on its way.
                chunkRefsReceived += batch.chunkRefs.count + batch.ackedRefs.count
                let deadline = now().addingTimeInterval(Self.chunkRefWait)
                for id in batch.chunkRefs where awaitedRefs[id] == nil {
                    if cache.contains(id) {
                        chunkRefsResolved += 1
                    } else if takesChunkRefs {
                        awaitedRefs[id] = deadline
                    } else {
                        chunkRefsExpired += 1
                    }
                }
                for id in batch.ackedRefs {
                    if cache.contains(id) { chunkRefsResolved += 1 } else { chunkRefsExpired += 1 }
                }
            }
            if let part = batch.snapshot, var pending = pendingReset {
                if part.part < 0 || pending.lastPart != nil
                    || !pending.seenParts.insert(part.part).inserted
                {
                    // A repeated index or a part after the last: the stream drifted.
                    rejectReset(&receipt)
                    return receipt
                }
                pending.entries.merge(part.entries) { _, new in new }
                if part.base != nil { pending.base = part.base }
                pending.treeID = part.treeID
                pending.partTreeIDs.insert(part.treeID)
                if part.last {
                    pending.complete = true
                    pending.lastPart = part.part
                }
                pendingReset = pending
            }
            let floor = pendingReset?.reset.opSeq ?? state.appliedOpSeq
            for record in batch.ops where record.opSeq > floor {
                if !options.ignoresNativeOps, case .nativeAppend(_, _, _, let bytes) = record.op,
                    bytes.isEmpty
                {
                    // A hollow append (B9: the owner strips a mirror's native bytes) reached a lane
                    // that keeps the native file, from a stream meant for a mirror. Applied, it
                    // would cut the file at its offset and the next append would leave zeros; the
                    // owner's tail never sends an empty one. Drift: start over from a listing.
                    laneReplicaLog.warning(
                        "LANEAPPLY \(self.treeRoot.path, privacy: .public): op \(record.opSeq, privacy: .public) is a native append without its bytes; resetting")
                    pendingOps.removeAll()
                    receipt.reattach = true
                    receipt.resetRequired = true
                    return receipt
                }
                pendingOps[record.opSeq] = record.op
            }
            progressed = progressed || !batch.ops.isEmpty || !batch.chunks.isEmpty
                || !batch.chunkRefs.isEmpty || !batch.ackedRefs.isEmpty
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
            // A blocked apply is retried with every frame, the keepalive included; so is a wait
            // on chunks another lane carries (B9 W2), which may have landed or run out. A lane
            // that takes no references (`takesChunkRefs`) never waits so.
            if state.blocked == nil, awaitedRefs.isEmpty {
                // A fence waiting on the transcript may be ready now.
                drainFences(&receipt, ready: ready)
                if receipt.accepted != nil { persist() }
                return receipt
            }
        }

        var missing = Set<String>()
        drain(&receipt, missing: &missing, ready: ready)
        if receipt.reattach { return receipt }
        persist()
        receipt.ack = ack(naming: missing, frameSeq: frame.frameSeq)
        return receipt
    }

    /// What this lane acks after frame `frameSeq`: its cursor and the chunks it lacks. Mid-reset
    /// the cursor is the reset's epoch, not the one this lane is leaving; and a whole listing
    /// waiting on chunks this host brings itself (B9 W2: another lane's, its own git's) acks
    /// nothing, since an ack naming no chunk would tell the owner the reset applied.
    private func ack(naming missing: Set<String>, frameSeq: UInt64) -> LaneAck? {
        if let pending = pendingReset {
            if holdResetAck { return nil }
            return LaneAck(
                subject: state.subject, epoch: pending.epoch, frameSeq: frameSeq,
                appliedOpSeq: 0, missingChunks: missing.sorted())
        }
        guard let epoch = state.epoch else { return nil }
        return LaneAck(
            subject: state.subject, epoch: epoch, frameSeq: frameSeq,
            appliedOpSeq: state.appliedOpSeq,
            transcriptSeq: state.checkpoint?.transcriptSeq,
            checkpointStepIndex: state.checkpoint?.stepIndex,
            missingChunks: missing.sorted())
    }

    /// B9 W2: drains again outside a frame, once a chunk this lane waits for landed in the shared
    /// cache through another lane (`landed`, a `LaneReceipt.landedChunks`), or its wait ran out:
    /// the receipt a frame would give, its ack naming the last frame handled and asking for what
    /// ran out. Nil when neither happened, or when a reset still waits on more and nothing ran
    /// out: it applies only whole. `ready` as for `receive`.
    public func resume(
        landed: Set<String> = [], ready: ((LaneAcceptedCheckpoint) -> Bool)? = nil
    ) -> LaneReceipt? {
        guard !awaitedRefs.isEmpty else { return nil }
        let time = now()
        let arrived = landed.count < awaitedRefs.count
            ? landed.contains(where: { awaitedRefs[$0] != nil })
            : awaitedRefs.keys.contains(where: { landed.contains($0) })
        guard arrived || awaitedRefs.values.contains(where: { time >= $0 }) else { return nil }
        let expired = settleAwaited()
        if pendingReset?.complete == true, !awaitedRefs.isEmpty, expired == 0 { return nil }
        return redrain(ready: ready)
    }

    /// B9 W2: takes into the shared cache what of the blobs in `file` (`LaneGitSeeder.export` of
    /// `blobs`) fills a file the pending reset lists: each blob read alone, kept only when its
    /// digest is the listed file's, and cut under `key` as the owner cuts it; only chunks the
    /// listing names and the cache lacks go in. Returns the chunks and bytes put there.
    @discardableResult
    public func ingestLocalSeed(
        _ file: URL, blobs: [LaneGitBlob], key: HydrangeaLaneKey
    ) -> (chunks: Int, bytes: Int) {
        guard let pending = pendingReset, let handle = try? FileHandle(forReadingFrom: file) else {
            return (0, 0)
        }
        defer { try? handle.close() }
        var reader = LaneGitBatchReader(handle)
        let cutter = LaneCapturer(root: treeRoot.path, key: key)
        var filled = (chunks: 0, bytes: 0)
        for blob in blobs {
            // Out of step with what was asked for: nothing after it is trusted.
            guard let object = reader.next(), object.oid == blob.oid else { break }
            guard let data = object.data else { continue }
            let digest = HydrangeaLaneKey.digest(data)
            guard let entry = blob.paths.lazy.compactMap({ pending.entries[$0] })
                .first(where: { $0.kind == .file && $0.digest == digest }),
                let names = entry.chunks.map({ Set($0) })
            else { continue }
            for (id, chunk) in cutter.cut(data) where names.contains(id) && !cache.contains(id) {
                cache.put(id, chunk)
                seedLanded.insert(id)
                filled.chunks += 1
                filled.bytes += chunk.count
            }
        }
        chunksSeeded += filled.chunks
        bytesSeeded += filled.bytes
        seedFilled += filled.chunks
        return filled
    }

    /// B9 W2: ends the fill from the follower's own git that `request` asked for: the reset
    /// drains again as a frame would and asks the owner only for what its git did not hold, and
    /// the receipt's `landedChunks` are the chunks the fill put in the shared cache (another lane
    /// may wait for them). A reset that changed since (a newer one arrived) drains as it stands.
    /// `ready` as for `receive`.
    public func finishLocalSeed(
        _ request: LaneLocalSeedRequest, ready: ((LaneAcceptedCheckpoint) -> Bool)? = nil
    ) -> LaneReceipt {
        if pendingReset?.seedToken == request.token, pendingReset?.localSeed == .reading {
            pendingReset?.localSeed = .done
            if seedFilled > 0 { seededFromGit += 1 }
        }
        seedFilled = 0
        var receipt = redrain(ready: ready)
        receipt.landedChunks.formUnion(seedLanded)
        seedLanded.removeAll()
        return receipt
    }

    /// B9 W2: gives up the fill `request` asked for, which will not finish (the lane changed or
    /// froze meanwhile): the reset no longer waits on it, and its next drain asks the owner for
    /// every chunk it lacks.
    public func cancelLocalSeed(_ request: LaneLocalSeedRequest) {
        seedFilled = 0
        seedLanded.removeAll()
        guard pendingReset?.seedToken == request.token, pendingReset?.localSeed == .reading else {
            return
        }
        pendingReset?.localSeed = .done
    }

    /// Drains outside a frame and gives the receipt a frame would, its ack naming the last frame
    /// handled.
    private func redrain(ready: ((LaneAcceptedCheckpoint) -> Bool)?) -> LaneReceipt {
        touched.removeAll()
        backedUp.removeAll()
        parked.removeAll()
        newlyPending.removeAll()
        partialNoted.removeAll()
        var receipt = LaneReceipt()
        var missing = Set<String>()
        drain(&receipt, missing: &missing, ready: ready)
        receipt.touched = touched
        receipt.backedUp = backedUp
        receipt.parked = parked
        receipt.reconciles = newlyPending
        receipt.partial = partialNoted
        if receipt.reattach { return receipt }
        persist()
        receipt.ack = ack(naming: missing, frameSeq: lastFrameSeq)
        return receipt
    }

    /// Drops the awaited chunks the cache holds now, and those whose own wait ran out: those are
    /// asked for. Returns how many ran out.
    @discardableResult
    private func settleAwaited() -> Int {
        guard !awaitedRefs.isEmpty else { return 0 }
        let time = now()
        var expired = 0
        for (id, deadline) in awaitedRefs {
            if cache.contains(id) {
                awaitedRefs[id] = nil
                chunkRefsResolved += 1
            } else if time >= deadline {
                awaitedRefs[id] = nil
                expired += 1
            }
        }
        chunkRefsExpired += expired
        return expired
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
        holdResetAck = false
        settleAwaited()
        if var pending = pendingReset {
            guard pending.complete else { return }
            if pending.listingOnly, !pending.ownTreeAdopted {
                // B9 W2: no listing travelled: this lane's own tree is the listing once it would
                // declare it (`localTreeID`) and its ID is the owner's, and nothing else is.
                // Refused, the next attach declares no tree, so the owner sends the listing.
                guard pending.entries.isEmpty, localTreeID == pending.reset.manifestID else {
                    declinesTree = true
                    rejectReset(&receipt)
                    return
                }
                pending.entries = state.entries
                pending.ownTreeAdopted = true
                pendingReset = pending
            }
            guard pending.verified else {
                rejectReset(&receipt)
                return
            }
            var seedable: [String: LaneEntry] = [:]
            var lacking = Set<String>()
            for (path, entry) in pending.entries {
                // What `finishReset` writes: a path whose content differs, or one held by digest
                // only that the listing carries the chunks of now (D13: it may never have been
                // written here).
                if let current = state.entries[path], current.sameContent(as: entry),
                    current.chunks != nil || entry.chunks == nil
                {
                    continue
                }
                let absent = (entry.chunks ?? []).filter { !cache.contains($0) }
                guard !absent.isEmpty else { continue }
                lacking.formUnion(absent)
                if entry.kind == .file { seedable[path] = entry }
            }
            // B9 W2: the base its own git fills from: the listing's, marked as the one this
            // follower declared, or what it declared while no reset ever completed here (its
            // tree empty, or only read off the disk: `seededPaths`), `seedBase`.
            let fresh = state.entries.isEmpty || state.seededPaths != nil
            let fillBase = pending.reset.seed?.effective == .base
                ? pending.base : fresh ? seedBase : nil
            if !lacking.isEmpty, pending.localSeed == .notAsked, let base = fillBase,
                seedable.values.reduce(0, { $0 + $1.size }) >= Self.localSeedMinimumBytes
            {
                // B9 W2: its own git fills what it holds at that base first
                // (`LaneReceipt.localSeed`), and the owner is asked for the rest after.
                nextSeedToken += 1
                pendingReset?.localSeed = .reading
                pendingReset?.seedToken = nextSeedToken
                receipt.localSeed = LaneLocalSeedRequest(
                    base: base, entries: seedable, token: nextSeedToken)
                holdResetAck = true
                return
            }
            if pending.localSeed == .reading {
                holdResetAck = true
                return
            }
            // B9 W2: a chunk another lane carries is waited for, not asked for.
            missing = lacking.filter { awaitedRefs[$0] == nil }
            guard lacking.isEmpty else {
                if missing.isEmpty { holdResetAck = true }
                return
            }
            finishReset(pending, &receipt)
            // A blocked reset holds everything after it: the ops resume from its position.
            if receipt.reattach || receipt.blocked != nil { return }
            if pending.ownTreeAdopted { seededListingOnly += 1 }
            declinesTree = false
        }
        var stopped = false
        // Canary 1039: the ops about to apply, in order, are announced in one call, as a reset's
        // paths are (`finishReset`): an op that then waits on a chunk was announced early, which
        // only lets the window cover it.
        if announcesAppliedOps, let announcesWrites, pendingOps[state.appliedOpSeq + 1] != nil {
            let paths = Self.appliedOpPaths(pendingOps, after: state.appliedOpSeq)
            if !paths.isEmpty { announcesWrites(paths) }
        }
        while let op = pendingOps[state.appliedOpSeq + 1] {
            let lacking = op.chunkIDs.filter { !cache.contains($0) }
            if !lacking.isEmpty {
                // B9 W2: a chunk another lane carries is waited for, not asked for.
                missing.formUnion(lacking.filter { awaitedRefs[$0] == nil })
                break
            }
            applyingOpSeq = state.appliedOpSeq + 1
            switch apply(op) {
            case .applied(let files):
                receipt.filesWritten += files
            case .missing(let ids):
                missing.formUnion(ids)
                return
            case .blocked(let block):
                // Deferred (D6): the op stays pending and the cursor before it, so the ack
                // repeats the old position and the next frame tries again.
                noteBlock(block, &receipt)
                stopped = true
            }
            if stopped { break }
            pendingOps[state.appliedOpSeq + 1] = nil
            state.appliedOpSeq += 1
            receipt.opsApplied += 1
            clearBlock(&receipt)
        }
        if !stopped, missing.isEmpty, let lowest = pendingOps.keys.min(),
            lowest > state.appliedOpSeq + 1
        {
            // A hole no frame on this connection will fill: replay from the cursor. What is held
            // past it goes: the replay brings it again, and an op an earlier stream left in
            // flight must not apply once the hole fills.
            pendingOps.removeAll()
            receipt.reattach = true
            return
        }
        drainFences(&receipt, ready: ready)
    }

    /// Canary 1039: the tree paths of the ops held from `after + 1` on with no gap (what the next
    /// drain applies at most), each once, in order: a write's, symlink's or removal's path, both
    /// of a rename's. Native and base ops touch no tree path.
    static func appliedOpPaths(_ ops: [UInt64: LaneOp], after: UInt64) -> [String] {
        var paths: [String] = []
        var seen = Set<String>()
        var next = after &+ 1
        while let op = ops[next] {
            for path in op.paths where seen.insert(path).inserted { paths.append(path) }
            next &+= 1
        }
        return paths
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
                // A tree with parked ops is not the lane's by design: it cannot be verified.
                if let expected = fence.treeID, fence.accepted.laneOpSeq == state.appliedOpSeq,
                    state.pendingReconcile == nil, expected != state.treeID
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
        guard let cut, cut.byteLength > 0, !options.ignoresNativeOps else { return true }
        guard let url = nativeURL(cut.relativePath),
            let handle = try? FileHandle(forReadingFrom: url)
        else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Int(cut.byteLength)),
            UInt64(data.count) == cut.byteLength
        else { return false }
        return cut.sha256.isEmpty || HydrangeaLaneKey.digest(data) == cut.sha256.lowercased()
    }

    /// Drops a reset that did not verify: the tree is untouched and the owner is asked for a
    /// fresh listing.
    private func rejectReset(_ receipt: inout LaneReceipt) {
        pendingReset = nil
        resetsRejected += 1
        receipt.reattach = true
        receipt.resetRequired = true
    }

    /// Completes a verified reset in two phases (D6). The first changes nothing: it finds what
    /// stands in the way and backs up and verifies the pre-image of every path the reset removes
    /// or overwrites; any failure leaves the reset pending, the tree and the state as they were,
    /// and the lane blocked. The second, announced by `apply-intent.json`, makes the changes; a
    /// change that fails there blocks too, with every pre-image it reached already backed up.
    private func finishReset(_ pending: PendingReset, _ receipt: inout LaneReceipt) {
        var written = 0
        applyingOpSeq = pending.reset.opSeq
        let removals = state.entries.keys.sorted().filter { pending.entries[$0] == nil }
        let writes = pending.entries.keys.sorted().filter { path in
            guard let current = state.entries[path] else { return true }
            let entry = pending.entries[path]!
            return !(current.sameContent(as: entry) && (current.chunks != nil || entry.chunks == nil))
        }
        let prepared: [String: LanePrepared]
        do {
            prepared = try prepareReset(pending, removals: removals, writes: writes)
        } catch let failure as PathFailure {
            noteBlock(blockedApply(failure.path, failure.error, reset: true), &receipt)
            return
        } catch {
            return
        }
        if !removals.isEmpty || !writes.isEmpty {
            let intent = LaneApplyIntent(
                epoch: pending.epoch, opSeq: pending.reset.opSeq, manifestID: pending.reset.manifestID,
                backups: prepared.values.compactMap { $0.backup?.directory }.sorted(), started: Date())
            guard writeIntent(intent) else {
                noteBlock(LaneApplyBlock(
                    path: Self.intentName, opSeq: pending.reset.opSeq,
                    reason: "the reset's apply intent could not be written", reset: true), &receipt)
                return
            }
        }
        if let announcesWrites, !removals.isEmpty || !writes.isEmpty {
            announcesWrites(removals + writes)
        }
        resetPrepared = prepared
        defer { resetPrepared = nil }
        // Non-destructive: the listing is judged against the disk afresh, so the set is rebuilt;
        // paths it holds keep the pre-image the disk has, not the listing's entry.
        let preImages = state.entries
        let heldFrom = newlyPending.count
        if options.followerPolicy == .nonDestructive { state.pendingReconcile = nil }
        for path in removals {
            if discardedResetPaths.contains(path) {
                holdDiscarded(path, .resetOmission, intended: nil)
                continue
            }
            let parkedBefore = parked.count + newlyPending.count
            if let block = remove(path, reason: .resetOmission) {
                stopReset(block, &receipt)
                return
            }
            if parked.count + newlyPending.count == parkedBefore { written += 1 }
        }
        for path in writes {
            let entry = pending.entries[path]!
            if discardedResetPaths.contains(path) {
                holdDiscarded(path, .overwrite, intended: entry.digest)
                continue
            }
            let parkedBefore = parked.count + newlyPending.count + partialNoted.count
            switch apply(entry.op(at: path)) {
            case .missing(let ids):
                // A chunk in the cache did not assemble to the digest: ask for it afresh.
                receipt.reattach = true
                receipt.resetRequired = true
                for id in ids { cache.remove(id) }
                return
            case .blocked(let block):
                stopReset(block, &receipt)
                return
            case .applied:
                break
            }
            if parked.count + newlyPending.count + partialNoted.count == parkedBefore { written += 1 }
        }
        state.entries = pending.entries
        for item in newlyPending[heldFrom...] { state.entries[item.path] = preImages[item.path] }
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
        discardedResetPaths.removeAll()
        clearBlock(&receipt)
        // The intent goes only once lane.json holds what the reset did.
        persist()
        try? FileManager.default.removeItem(at: stateRoot.appendingPathComponent(Self.intentName))
    }

    private struct PathFailure: Error {
        var path: String
        var error: Error
    }

    /// A reset's first phase: every path it will remove or overwrite (in a destructive replica;
    /// a non-destructive one backs up each overwrite itself and removes nothing) is looked at
    /// before anything is copied, then backed up and verified. Changes nothing in the tree.
    private func prepareReset(
        _ pending: PendingReset, removals: [String], writes: [String]
    ) throws -> [String: LanePrepared] {
        guard options.followerPolicy == .destructive else { return [:] }
        var changing: [String] = []
        for path in removals where !discardedResetPaths.contains(path) {
            if options.parkRoot != nil, collides(path, with: nil) { continue }
            changing.append(path)
        }
        let removed = changing
        var emptied: Set<String> = []
        for path in writes where !discardedResetPaths.contains(path) {
            let entry = pending.entries[path]!
            // A digest-only entry changes nothing on disk (D13).
            if entry.kind == .file, entry.chunks == nil { continue }
            if options.parkRoot != nil, collides(path, with: entry) { continue }
            // A directory the reset's own removals empty (a/b removed, file a written) is pruned
            // before the write; whether it really went is the write's to find.
            if removed.contains(where: { $0.hasPrefix(path + "/") }) { emptied.insert(path) }
            changing.append(path)
        }
        // Everything in the way is found before anything is copied.
        for path in changing {
            do {
                _ = try inspect(path)
            } catch LaneBackupError.directoryInTheWay where emptied.contains(path) {
                continue
            } catch {
                throw PathFailure(path: path, error: error)
            }
        }
        var prepared: [String: LanePrepared] = [:]
        for path in changing where !emptied.contains(path) {
            do { prepared[path] = try backUp(path) } catch { throw PathFailure(path: path, error: error) }
        }
        return prepared
    }

    /// A change in a reset's second phase failed: the tree is part-way, so the epoch goes (only a
    /// reset says what is there now) while the reset stays pending and is retried.
    private func stopReset(_ block: LaneApplyBlock, _ receipt: inout LaneReceipt) {
        var block = block
        block.reset = true
        block.opSeq = applyingOpSeq
        noteBlock(block, &receipt)
        state.epoch = nil
    }

    private func writeIntent(_ intent: LaneApplyIntent) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(intent) else { return false }
        return (try? data.write(to: stateRoot.appendingPathComponent(Self.intentName), options: .atomic))
            != nil
    }

    /// Records `block` as where the lane stands, keeping when it began if it is the same block.
    private func noteBlock(_ block: LaneApplyBlock, _ receipt: inout LaneReceipt) {
        var block = block
        if let prior = state.blocked, prior.path == block.path, prior.opSeq == block.opSeq,
            prior.reset == block.reset
        {
            block.since = prior.since
        } else {
            receipt.blockChanged = true
        }
        state.blocked = block
        receipt.blocked = block
    }

    /// An apply went through: a block before it is over, and so are the backups kept for it.
    private func clearBlock(_ receipt: inout LaneReceipt) {
        retainedBackups.removeAll()
        guard let prior = state.blocked else { return }
        state.blocked = nil
        receipt.unblocked = prior
    }

    private func blockedApply(_ path: String, _ error: Error, reset: Bool = false) -> LaneApplyBlock {
        let reason: String
        let code: Int32?
        switch error {
        case let failure as LaneBackupError:
            reason = failure.description
            code = failure.errno
        case let failure as LaneFileError:
            reason = "\(failure.operation) failed: \(String(cString: strerror(failure.code)))"
            code = failure.code
        default:
            reason = "\(error)"
            code = nil
        }
        return LaneApplyBlock(path: path, opSeq: applyingOpSeq, reason: reason, errno: code, reset: reset)
    }

    private func holdDiscarded(
        _ path: String, _ operation: PendingReconcile.Operation, intended: String?
    ) {
        hold(
            path, operation, intended: intended,
            reason: "an operator discarded a blocked apply; local copy kept", cause: .backupFailed)
    }

    /// The operator's way past a blocked apply (D6): the local copy stays as it is and the lane's
    /// intent for the path is kept as pending reconcile (cause `.backupFailed`), as a
    /// non-destructive replica holds it. A blocked op is consumed (the cursor moves past it); a
    /// blocked reset completes with the path held on its next retry (the next frame), and its
    /// block stays until then. Returns the block discarded; nil when nothing is blocked.
    @discardableResult
    public func discardBlockedApply() -> LaneApplyBlock? {
        guard let block = state.blocked else { return nil }
        if block.reset {
            discardedResetPaths.insert(block.path)
            return block
        }
        if block.opSeq == state.appliedOpSeq + 1 {
            applyingOpSeq = block.opSeq
            var operation = PendingReconcile.Operation.overwrite
            var intended: String?
            switch pendingOps[block.opSeq] {
            case .delete?: operation = .delete
            case .rename?: operation = .renameSource
            case .write(_, _, _, let digest, _)?: intended = digest
            case .symlink(_, let target)?: intended = HydrangeaLaneKey.digest(Data(target.utf8))
            default: break
            }
            holdDiscarded(block.path, operation, intended: intended)
            pendingOps[block.opSeq] = nil
            state.appliedOpSeq = block.opSeq
        }
        state.blocked = nil
        retainedBackups.removeAll()
        persist()
        return block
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

    /// `blocked`: the apply was deferred (D6), nothing at the path changed, and the caller holds
    /// the cursor before it.
    private enum ApplyResult { case applied(Int), missing([String]), blocked(LaneApplyBlock) }

    private func apply(_ op: LaneOp) -> ApplyResult {
        switch op {
        case .write(let path, let executable, let size, let digest, let chunks):
            let entry = LaneEntry(
                kind: .file, executable: executable, size: size, digest: digest, chunks: chunks)
            guard let chunks else {
                if options.followerPolicy == .nonDestructive,
                    holdWrite(path, entry, operation: .digestOnly)
                {
                    return .applied(0)
                }
                if collides(path, with: entry) {
                    park(path, entry: entry, data: nil)
                    return .applied(0)
                }
                // D13: the lane cannot send these bytes (over the owner's size limit, or
                // unreadable there), so whatever the tree holds at the path stays; a path with
                // nothing there is only marked.
                state.entries[path] = entry
                resolvePending(path)
                markPartial(path, entry)
                return .applied(0)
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
            if options.followerPolicy == .nonDestructive,
                holdWrite(path, entry, operation: .overwrite)
            {
                return .applied(0)
            }
            if collides(path, with: entry) {
                park(path, entry: entry, data: data)
                return .applied(0)
            }
            guard safeURL(path) != nil else { return .applied(0) }
            do { try prepare(path) } catch { return .blocked(blockedApply(path, error)) }
            do {
                try writeFile(data, to: path, executable: executable)
            } catch {
                return .blocked(blockedApply(path, error))
            }
            state.entries[path] = entry
            state.partialPaths.removeAll { $0 == path }
            resolvePending(path)
            touched[path] = digest
            return .applied(1)
        case .symlink(let path, let target):
            guard let url = safeURL(path) else { return .applied(0) }
            let linked = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count),
                digest: HydrangeaLaneKey.digest(Data(target.utf8)), target: target)
            if options.followerPolicy == .nonDestructive,
                holdWrite(path, linked, operation: .overwrite)
            {
                return .applied(0)
            }
            if collides(path, with: linked) {
                park(path, entry: linked, data: nil)
                return .applied(0)
            }
            do { try prepare(path) } catch { return .blocked(blockedApply(path, error)) }
            let temp = url.deletingLastPathComponent()
                .appendingPathComponent(".lane-\(UUID().uuidString)")
            let fm = FileManager.default
            try? fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try fileSystem.createSymbolicLink(temp.path, target: target)
            } catch {
                return .blocked(blockedApply(path, error))
            }
            do {
                try fileSystem.rename(temp.path, to: url.path)
            } catch {
                try? fileSystem.remove(temp.path)
                return .blocked(blockedApply(path, error))
            }
            let digest = HydrangeaLaneKey.digest(Data(target.utf8))
            state.entries[path] = LaneEntry(
                kind: .symlink, size: UInt64(target.utf8.count), digest: digest, target: target)
            resolvePending(path)
            touched[path] = digest
            return .applied(1)
        case .delete(let path):
            if options.followerPolicy == .nonDestructive {
                return .applied(holdRemoval(path, operation: .delete) ? 0 : 1)
            }
            if let block = remove(path) { return .blocked(block) }
            return .applied(1)
        case .rename(let from, let to):
            guard let source = safeURL(from), let destination = safeURL(to),
                let entry = state.entries[from]
            else { return .applied(0) }
            if options.followerPolicy == .nonDestructive,
                holdRename(from: from, to: to, entry: entry)
            {
                return .applied(0)
            }
            if options.parkRoot != nil,
                collides(from, with: nil) || collides(to, with: entry)
                    || !FileManager.default.fileExists(atPath: source.path)
            {
                return adoptRename(from: from, to: to, entry: entry)
            }
            do { try prepare(from) } catch { return .blocked(blockedApply(from, error)) }
            do { try prepare(to) } catch { return .blocked(blockedApply(to, error)) }
            try? FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try fileSystem.rename(source.path, to: destination.path)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                // The source is gone already: nothing here to lose, and no retry would bring it
                // back (the next fence's tree check finds the difference).
                return .applied(0)
            } catch {
                return .blocked(blockedApply(from, error))
            }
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
            // A mirror's op is hollow (its bytes stripped by the owner): writing it would leave a
            // sparse file, so it only moves the cursor.
            guard !options.ignoresNativeOps, let url = nativeURL(relativePath) else {
                return .applied(0)
            }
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
            if !options.ignoresNativeOps, let url = nativeURL(relativePath) {
                try? FileManager.default.removeItem(at: url)
            }
            return .applied(0)
        }
    }

    /// Before a path changes: in a protected tree, a local version that is not what this replica
    /// last put there backed up and verified (`backUp`), then the pre-image into the journal.
    /// Throws, having changed nothing, when the pre-image cannot be kept or something stands at
    /// the path that the lane must not replace (a directory, a FIFO).
    @discardableResult
    private func prepare(_ path: String) throws -> LanePrepared {
        let prepared = try backUp(path)
        journal?.preserve(path, entry: state.entries[path], root: treeRoot)
        return prepared
    }

    /// What is at `path` before it changes: nil when nothing is. Throws when it cannot be looked
    /// at, when something other than a file or a symlink stands there, or when its bytes are in
    /// the cloud and a backup would have to read them.
    private func inspect(_ path: String) throws -> LaneFileStatus? {
        guard let url = safeURL(path) else { return nil }
        let status: LaneFileStatus
        do {
            status = try fileSystem.lstat(url.path)
        } catch let failure as LaneFileError where failure.code == ENOENT || failure.code == ENOTDIR {
            return nil
        } catch {
            throw LaneBackupError.unreadable((error as? LaneFileError)?.code ?? EIO)
        }
        switch status.kind {
        case .directory: throw LaneBackupError.directoryInTheWay
        case .other: throw LaneBackupError.notAFile
        case .regular, .symlink: break
        }
        if status.dataless, options.backupRoot != nil { throw LaneBackupError.dataless }
        return status
    }

    /// In a protected tree (`backupRoot`), sets aside the local version of `path` when it is not
    /// what this replica last put there (a seeded path, or one it never wrote, always counts).
    /// Whether it is is decided from a streamed digest, never by loading the file; a local file
    /// over `maxDigestBytes` counts as different without being read. A backup made for an apply
    /// that then blocked is reused while the file is unchanged.
    private func backUp(_ path: String) throws -> LanePrepared {
        if let cached = resetPrepared?[path] { return cached }
        guard let status = try inspect(path) else { return LanePrepared() }
        guard let backupRoot = options.backupRoot, let url = safeURL(path) else {
            return LanePrepared(status: status)
        }
        let known = state.entries[path]
        var differs = seededPath(path) || known == nil
        let retained = retainedBackups[path].flatMap {
            $0.size == status.size && $0.sourceMtime == status.mtime ? $0 : nil
        }
        var localDigest: String?
        if !differs || retained != nil {
            if status.kind == .symlink {
                let target: String
                do {
                    target = try fileSystem.readlink(url.path)
                } catch {
                    throw LaneBackupError.unreadable((error as? LaneFileError)?.code ?? EIO)
                }
                localDigest = HydrangeaLaneKey.digest(Data(target.utf8))
                if !differs, let known { differs = known.kind != .symlink || known.target != target }
            } else if status.size <= maxDigestBytes {
                let digest = try LaneBackup.digest(of: url.path, fileSystem: fileSystem)
                localDigest = digest
                if !differs, let known { differs = known.kind != .file || known.digest != digest }
            } else {
                differs = true
            }
        }
        guard differs else { return LanePrepared(status: status) }
        if let retained, localDigest == nil || localDigest == retained.digest {
            return LanePrepared(status: status, backup: retained)
        }
        let record = try LaneBackup.preserve(
            path: path, from: treeRoot, into: backupRoot, opSeq: applyingOpSeq,
            fileSystem: fileSystem)
        retainedBackups[path] = record
        backedUp.append(path)
        return LanePrepared(status: status, backup: record)
    }

    /// A path held by digest only (D13), with why.
    private func markPartial(_ path: String, _ entry: LaneEntry) {
        if !state.partialPaths.contains(path) {
            state.partialPaths.append(path)
            state.partialPaths.sort()
        }
        partialNoted[path] = Self.partialReason(entry)
    }

    static func partialReason(_ entry: LaneEntry) -> String {
        entry.isUnavailable ? "unavailable" : "oversized"
    }

    // MARK: - Non-destructive apply (`LaneFollowerPolicy.nonDestructive`)

    private enum Occupant { case file, symlink, directory }

    /// What is at `url` now, a symlink (even a dangling one) as itself; nil when nothing is. Read
    /// from the disk, never from `state.entries`.
    private func occupant(at url: URL) -> Occupant? {
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: url.path)) != nil { return .symlink }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        return isDirectory.boolValue ? .directory : .file
    }

    /// Parks one refused operation: the disk and `entries` stay as they are.
    private func hold(
        _ path: String, _ operation: PendingReconcile.Operation, intended: String?, reason: String,
        cause: PendingReconcile.Cause? = nil
    ) {
        let item = PendingReconcile(
            path: path, operation: operation, reason: reason,
            epoch: pendingReset?.epoch ?? state.epoch, ownerGeneration: state.ownerGeneration,
            opSeq: applyingOpSeq, intendedDigest: intended, cause: cause)
        var log = state.pendingReconcile ?? PendingReconcileLog()
        log.park(item)
        state.pendingReconcile = log
        newlyPending.append(item)
        if cause == .localEdit { markUnwritten(path) }
    }

    private func isUnwritten(_ path: String) -> Bool { state.unwrittenPaths?.contains(path) == true }

    private func markUnwritten(_ path: String) {
        guard !isUnwritten(path) else { return }
        state.unwrittenPaths = (state.unwrittenPaths ?? []) + [path]
    }

    /// The lane's newest intent for `path` was applied or needs nothing: no longer pending, and
    /// whatever is on disk there is the lane's again (or nothing).
    private func resolvePending(_ path: String) {
        if state.unwrittenPaths != nil {
            state.unwrittenPaths?.removeAll { $0 == path }
            if state.unwrittenPaths?.isEmpty == true { state.unwrittenPaths = nil }
        }
        guard var log = state.pendingReconcile else { return }
        log.resolve(path)
        state.pendingReconcile = log.isEmpty ? nil : log
    }

    /// A write of `entry` at `path`. True: nothing is written, because the path already exists
    /// locally (parked, or already holding exactly this, which resolves it). False: the path is
    /// free, a pure add, and the caller goes on to write it.
    private func holdWrite(
        _ path: String, _ entry: LaneEntry, operation: PendingReconcile.Operation
    ) -> Bool {
        guard let url = safeURL(path), occupant(at: url) != nil else { return false }
        let local = operation == .digestOnly ? nil : Self.localVersion(url)
        if let local, local.kind == entry.kind, local.digest == entry.digest {
            state.entries[path] = entry
            state.partialPaths.removeAll { $0 == path }
            resolvePending(path)
            return true
        }
        if operation == .overwrite {
            // The unmodified-copy rule (owner decision 2026-10-25): an untouched local copy, with
            // its pre-image safely backed up, is overwritten; anything else is held.
            // A path the lane never wrote is unmodified only once the disk holds the lane's newest
            // intended version again (the follower reverted its edit): `entries` holds the
            // pre-image the disk had, which says nothing about who wrote it.
            let unmodified: Bool
            if isUnwritten(path) {
                unmodified = local != nil
                    && state.pendingReconcile?.records[path]?.intendedDigest == local?.digest
            } else {
                unmodified = Self.isUnmodified(
                    url, known: state.entries[path], seeded: seededPath(path))
            }
            guard unmodified else {
                hold(
                    path, operation, intended: entry.digest,
                    reason: "lane wrote a path whose local copy was edited; local copy kept",
                    cause: .localEdit)
                return true
            }
            guard backUpPreImage(path, url) else {
                hold(
                    path, operation, intended: entry.digest,
                    reason: "pre-overwrite backup unavailable; local copy kept",
                    cause: .backupFailed)
                return true
            }
            return false
        }
        hold(
            path, operation, intended: entry.digest,
            reason: "lane holds the file by digest only (over the size limit); local copy kept")
        if !isUnwritten(path),
            !Self.isUnmodified(url, known: state.entries[path], seeded: seededPath(path))
        {
            markUnwritten(path)
        }
        return true
    }

    private func seededPath(_ path: String) -> Bool { state.seededPaths?.contains(path) == true }

    /// Whether what is at `url` is exactly what the replica last put there: a file or symlink of the
    /// recorded kind and digest, not a path the replica only read off the disk at seed time. The
    /// file is hashed through a mapped view, never loaded whole; one over the capture size limit
    /// or of a different size than recorded is "different" without being read.
    private static func isUnmodified(_ url: URL, known: LaneEntry?, seeded: Bool) -> Bool {
        guard !seeded, let known else { return false }
        let fm = FileManager.default
        if let target = try? fm.destinationOfSymbolicLink(atPath: url.path) {
            return known.kind == .symlink
                && HydrangeaLaneKey.digest(Data(target.utf8)) == known.digest
        }
        guard known.kind == .file, known.size <= LaneCapturer.defaultMaxFileBytes,
            let attributes = try? fm.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.size] as? NSNumber)?.uint64Value == known.size
        else { return false }
        // An empty file cannot be mapped.
        guard known.size > 0 else { return HydrangeaLaneKey.digest(Data()) == known.digest }
        guard let mapped = try? Data(contentsOf: url, options: .alwaysMapped) else { return false }
        return HydrangeaLaneKey.digest(mapped) == known.digest
    }

    /// Copies the pre-image of `path` under the backup root through `LaneBackup` (a verified copy
    /// in its own `<ms>-<opSeq>-<uuid8>/<path>` directory, so two pre-images of one path are both
    /// kept), unconditionally: `prepare` skips a copy that matches what the replica wrote, which is
    /// exactly the case this rule overwrites. False when there is no backup root or the copy did
    /// not verify, so the caller does not overwrite.
    private func backUpPreImage(_ path: String, _ url: URL) -> Bool {
        guard let backupRoot = options.backupRoot,
            (try? LaneBackup.preserve(
                path: path, from: treeRoot, into: backupRoot, opSeq: applyingOpSeq,
                fileSystem: fileSystem)) != nil
        else { return false }
        backedUp.append(path)
        return true
    }

    /// A removal of `path`. True: it exists locally and is parked. False: nothing there to
    /// remove, so only the replica's bookkeeping is cleared (no pruning, no disk write).
    private func holdRemoval(_ path: String, operation: PendingReconcile.Operation) -> Bool {
        if let url = safeURL(path), occupant(at: url) != nil {
            hold(
                path, operation, intended: nil,
                reason: operation == .resetOmission
                    ? "reset listing omits a path that exists locally"
                    : "lane deleted a path that exists locally")
            return true
        }
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        resolvePending(path)
        return false
    }

    /// A rename: moving an existing source deletes its path, so it is parked whole, source and
    /// target (the target is recorded even when free, since its add is not executed either). A
    /// source that is not on disk moves nothing: the rename goes on and fails as it always did.
    private func holdRename(from: String, to: String, entry: LaneEntry) -> Bool {
        guard let source = safeURL(from), occupant(at: source) != nil else { return false }
        hold(from, .renameSource, intended: nil, reason: "lane renamed a path that exists locally")
        hold(
            to, .renameTarget, intended: entry.digest,
            reason: "lane renamed a path onto this one; the rename was not applied")
        return true
    }

    // MARK: - Adopt-as-baseline (C5 P8)

    /// Whether the tree's own version of `path` stands in the lane's way: an adopting replica finds
    /// it neither what it last knew there (its baseline) nor what the lane puts there now.
    private func collides(_ path: String, with lane: LaneEntry?) -> Bool {
        guard options.parkRoot != nil, let url = safeURL(path) else { return false }
        let local = Self.localVersion(url)
        func same(_ entry: LaneEntry?) -> Bool {
            guard let local else { return entry == nil }
            guard let entry else { return false }
            return local.kind == entry.kind && local.digest == entry.digest
        }
        return !same(state.entries[path]) && !same(lane)
    }

    /// The kind and digest of what is at `url` now (a symlink's target, not what it points at);
    /// nil when nothing is.
    private static func localVersion(_ url: URL) -> (kind: LaneEntry.Kind, digest: String)? {
        let fm = FileManager.default
        if let target = try? fm.destinationOfSymbolicLink(atPath: url.path) {
            return (.symlink, HydrangeaLaneKey.digest(Data(target.utf8)))
        }
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue,
            let data = fm.contents(atPath: url.path)
        else { return nil }
        return (.file, HydrangeaLaneKey.digest(data))
    }

    /// Leaves the tree's version of `path` where it is, adopts the lane's entry as the baseline, and
    /// sets the lane's version aside under `<parkRoot>/<stamp>/<path>` through a temp file and a
    /// rename, so an aside copy is whole or absent.
    private func park(_ path: String, entry: LaneEntry?, data: Data?) {
        var aside: String?
        if let parkRoot = options.parkRoot, let entry {
            let stamp = "\(Int(Date().timeIntervalSince1970 * 1000))-\(applyingOpSeq)"
            if let target = Self.contained(path, in: parkRoot.appendingPathComponent(stamp)) {
                let fm = FileManager.default
                let directory = target.deletingLastPathComponent()
                try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
                let temp = directory.appendingPathComponent(".lane-\(UUID().uuidString)")
                var made = false
                switch entry.kind {
                case .symlink:
                    made = (try? fm.createSymbolicLink(
                        atPath: temp.path, withDestinationPath: entry.target ?? "")) != nil
                case .file:
                    if let data {
                        made = fm.createFile(
                            atPath: temp.path, contents: data,
                            attributes: [.posixPermissions: entry.executable ? 0o755 : 0o644])
                    }
                }
                if made, posixRename(temp.path, target.path) == 0 {
                    aside = "\(stamp)/\(path)"
                } else {
                    try? fm.removeItem(at: temp)
                }
            }
        }
        state.entries[path] = entry
        state.partialPaths.removeAll { $0 == path }
        if let entry, entry.kind == .file, entry.chunks == nil {
            state.partialPaths.append(path)
            state.partialPaths.sort()
        }
        parked.append(LaneParked(path: path, entry: entry, opSeq: applyingOpSeq, aside: aside))
    }

    /// A rename an adopting replica cannot make as one rename(2): its source is gone or is the
    /// tree's own version, or its destination is. It becomes the removal of `from` and the write of
    /// `entry` at `to`, each parked on its own when it collides. The bytes come from the source
    /// while it is still the lane's version, else from the cache; when neither has them nothing
    /// changes and the chunks are asked for.
    private func adoptRename(from: String, to: String, entry: LaneEntry) -> ApplyResult {
        var data: Data?
        if entry.kind == .file, let chunks = entry.chunks {
            if let url = safeURL(from), let bytes = FileManager.default.contents(atPath: url.path),
                HydrangeaLaneKey.digest(bytes) == entry.digest
            {
                data = bytes
            } else {
                let lacking = chunks.filter { !cache.contains($0) }
                guard lacking.isEmpty else { return .missing(lacking) }
                var joined = Data(capacity: Int(entry.size))
                for id in chunks { joined.append(cache.get(id) ?? Data()) }
                guard HydrangeaLaneKey.digest(joined) == entry.digest else {
                    for id in chunks { cache.remove(id) }
                    return .missing(chunks)
                }
                data = joined
            }
        }
        if let block = remove(from) { return .blocked(block) }
        if collides(to, with: entry) {
            park(to, entry: entry, data: data)
            return .applied(1)
        }
        switch entry.kind {
        case .symlink:
            return apply(.symlink(path: to, target: entry.target ?? ""))
        case .file:
            guard let data else { return apply(entry.op(at: to)) }
            guard safeURL(to) != nil else { return .applied(0) }
            do { try prepare(to) } catch { return .blocked(blockedApply(to, error)) }
            do {
                try writeFile(data, to: to, executable: entry.executable)
            } catch {
                return .blocked(blockedApply(to, error))
            }
            state.entries[to] = entry
            state.partialPaths.removeAll { $0 == to }
            touched[to] = entry.digest
            return .applied(1)
        }
    }

    private func write(_ data: Data, to path: String, executable: Bool) -> Bool {
        (try? writeFile(data, to: path, executable: executable)) != nil
    }

    /// Writes `data` at `path` through a temp file and a rename, the failing call's errno kept.
    private func writeFile(_ data: Data, to path: String, executable: Bool) throws {
        guard let url = safeURL(path) else {
            throw LaneFileError(code: EINVAL, operation: "write", path: path)
        }
        let directory = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".lane-\(UUID().uuidString)")
        do {
            try fileSystem.createFile(
                temp.path, contents: data, permissions: executable ? 0o755 : 0o644, exclusive: true)
        } catch {
            try? fileSystem.remove(temp.path)
            throw error
        }
        // A rename never leaves a half-written file at `path`, and replaces a symlink rather
        // than writing through it.
        do {
            try fileSystem.rename(temp.path, to: url.path)
        } catch {
            try? fileSystem.remove(temp.path)
            throw error
        }
    }

    /// Removes `path` (a file or a symlink: never recursively). Returns the block when it could
    /// not: the pre-image could not be backed up, a directory or something else not a file stands
    /// there, or the unlink failed. Nothing changed then, `entries` included.
    @discardableResult
    private func remove(_ path: String, reason: PendingReconcile.Operation = .delete)
        -> LaneApplyBlock?
    {
        if options.followerPolicy == .nonDestructive {
            // Whatever the caller, a non-destructive replica never removes a path that exists.
            _ = holdRemoval(path, operation: reason)
            return nil
        }
        if collides(path, with: nil) {
            park(path, entry: nil, data: nil)
            return nil
        }
        let prepared: LanePrepared
        do { prepared = try prepare(path) } catch { return blockedApply(path, error) }
        guard let url = safeURL(path) else {
            state.entries[path] = nil
            state.partialPaths.removeAll { $0 == path }
            return nil
        }
        if prepared.status != nil {
            do {
                try fileSystem.remove(url.path)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                // Gone since it was looked at: what the removal wanted.
            } catch {
                return blockedApply(path, error)
            }
            touched[path] = .some(nil)
        }
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        prune(url.deletingLastPathComponent())
        return nil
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
