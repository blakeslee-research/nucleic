import Foundation
import HydrangeaCore
import HydrangeaProtocol
// h3-sdk-fix-6-r1: `Mutex` for `LaneHeldTree` (macOS 15 / Swift 6; the package's floor is macOS 27).
import Synchronization
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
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
    ///
    /// h3-sdk-fix-9 (review sdk-5, S8-8): `partialPaths` names two kinds of path (`LaneReplica.PartialKind`): one held
    /// by digest only (its entry is a file with no chunk list: "unavailable" or "oversized", as above), and one a
    /// rollback, or the undo of one, could not put back as its record says ("not restored"; the disk holds something
    /// else there). A path of the second kind used to read "oversized".
    public var partialReasons: [String: String] {
        Dictionary(uniqueKeysWithValues: partialPaths.map { path in
            (path, LaneReplica.PartialKind.of(
                path, in: entries, held: pendingReconcile?.records[path] != nil).reason)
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
                env: environment, timeout: listTimeout, outputLimit: 256 << 20),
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
                stdoutFile: file, timeout: exportTimeout,
                // h3-sdk-fix-10 (R9-7, H3-D237): the entries' own sizes plus git's header per object (under 100 bytes).
                // An EMPTY batch is the one input line `\n`, for which git prints ` missing\n` (9 bytes) and exits 0, and
                // the export returned true with that file before the bound: it gets one object's header allowance.
                outputLimit: blobs.isEmpty
                    ? 128
                    : Int(clamping: blobs.reduce(UInt64(0)) { $0 &+ $1.size } &+ 128 &* UInt64(blobs.count))),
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
    public private(set) var state: LaneReplicaState {
        // h3-sdk-fix-6-r1 (review sdk-3, F-7): any change of the state may have changed `entries`, so the folded index
        // of its keys is stale until rebuilt (`ensureEntryFolds`) or patched for one op's paths (`apply`). No `oldValue`
        // is read, so a change still happens in place (SE-0268): one store of a flag per change.
        didSet { entryFoldsCurrent = false }
    }
    public let journal: LaneUndoJournal?
    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): `state.entries`' keys by their fold (`HydrangeaPathBytes.foldKey`), so the
    /// key guard finds a held key in another letter case or normal form in one lookup. Valid only while
    /// `entryFoldsCurrent`.
    private var entryFolds: [String: [String]] = [:]
    private var entryFoldsCurrent = false
    /// h3-sdk-int-4 (assigned correction one): whether the volume of `treeRoot` folds letter case, asked ONCE when the
    /// replica opens its root (`LaneTreeGate.rootFoldsLetterCase`, through the root's own descriptor). True: the key
    /// guard compares by `HydrangeaPathBytes.foldKey` (letter case and normal form); false: by
    /// `HydrangeaPathBytes.canonicalKey` (normal form only), so `Makefile` and `makefile` are two entries there, as on
    /// its disk. The normal-form guard holds either way; the reserved prefixes (`.git`, `.nucleic`, the lanes' base)
    /// fold on every platform whatever this says (`LaneTreeGate`).
    ///
    /// h3-sdk-fix-7 (item 1, H3-D151): the answer errs on the folding side. Darwin asks `fpathconf(_PC_CASE_SENSITIVE)`
    /// (an error reads "folds"). Linux reads "folds" UNLESS the volume is KNOWN to keep names that differ only in case
    /// apart: its `statfs` type is one of `LaneVolumeCase.caseSensitiveLinuxTypes` (ext2/3/4, xfs, btrfs, tmpfs, ramfs,
    /// overlayfs, f2fs), and then the per-directory case-folding flag still makes it fold. Every other type (FUSE and
    /// virtiofs, which is how a macOS folder reaches a Linux guest, 9p, NFS, SMB/CIFS, vfat, exfat, ntfs3, ZFS, bcachefs,
    /// …), a failing or missing `fstatfs` and an architecture the call is not spelled for read "folds". Honest loss: on a
    /// Linux volume of unknown type that does keep such names apart, the guard holds them (pending reconcile) though the
    /// disk could have taken both. Residuals, stated and not read: the answer is per lane root, so a different file
    /// system mounted below the root (either platform), a case-folding flag on a subdirectory only, and an XFS made with
    /// ASCII-only folding (`-n version=ci`, deprecated) are not seen. A forced answer (the init's seam, DEBUG builds only)
    /// bypasses all of it.
    let volumeFoldsCase: Bool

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
    /// H3 (h3-lane-fix-1): where every walk to the root starts (opened by path), and the components from it down to
    /// `treeRoot` (each opened with no follow); relative prefixes of the tree no op may name (`LaneTreeGate`).
    private let treeAnchor: String
    private let rootWalk: [String]
    private let reservedPrefixes: [[String]]
    /// h3-sdk-fix-4-p1 (review 2, S2-D): why `treeRoot` is not reached from its anchor at all (not below it); nil when
    /// it is. Every access then blocks with this reason; nothing is opened by the root's own path.
    private let unanchoredReason: String?
    /// A root lane (`.projectRoot`): `.nucleic` is refused at any depth (h3-sdk-fix-4-p1, S1-B).
    private let isRootLane: Bool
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

    /// A replica whose root is opened by its own path (links above and at it followed, as the node's own choice of
    /// path): tests, and any caller outside the package. The node opens its lanes with `init(subject:treeRoot:anchor:…)`.
    public convenience init(
        subject: LaneSubject, treeRoot: URL, stateRoot: URL, cache: LaneChunkCache,
        options: LaneReplicaOptions = LaneReplicaOptions(),
        fileSystem: any LaneFileSystem = LiveLaneFileSystem()
    ) {
        self.init(
            subject: subject, treeRoot: treeRoot, anchor: nil, stateRoot: stateRoot, cache: cache,
            options: options, fileSystem: fileSystem)
    }

    /// H3 (h3-lane-fix-1, review S1-2): a replica whose root is reached from `anchor` (the follower's own checkout,
    /// the configured base of its lanes, or the node's own directory; `LaneReplica.anchor(for:checkout:nodeRoot:)`). The anchor
    /// is opened by its path (links above it are the user's own configuration); every component from it down to
    /// `treeRoot` is opened without following a link, by every access of the tree, and `treeRoot` is created the same
    /// way. A link there makes the whole lane a blocked apply with a readable reason, retried with each frame. Nil, or
    /// an anchor `treeRoot` is not below: the root itself is the anchor. `reservedPrefixes`: relative prefixes of the
    /// tree no op may name (a root lane: the configured base of the other lanes when it lies inside the checkout);
    /// a root lane (`.projectRoot`) always reserves `.nucleic`. Each prefix component is compared under the folding
    /// of `HydrangeaProtectedNames`. `volumeFoldsCase`: nil (every caller but the tests) asks the root's volume
    /// (`volumeFoldsCase`, h3-sdk-int-4); a value forces the answer (the tests' seam for the other kind of volume;
    /// h3-sdk-fix-8: in DEBUG builds only, a release build ignores it).
    package init(
        subject: LaneSubject, treeRoot: URL, anchor: URL?, reservedPrefixes: [[String]] = [],
        stateRoot: URL, cache: LaneChunkCache,
        options: LaneReplicaOptions = LaneReplicaOptions(),
        fileSystem: any LaneFileSystem = LiveLaneFileSystem(),
        volumeFoldsCase: Bool? = nil
    ) {
        self.treeRoot = treeRoot
        self.stateRoot = stateRoot
        self.cache = cache
        self.options = options
        self.fileSystem = fileSystem
        // h3-sdk-fix-4-p1 (review 2, S2-D): an anchor that is missing is made first (the user's or the node's
        // configured location, as before), so that "below it" can be decided on the folders themselves.
        if let anchor, fileSystem is LiveLaneFileSystem {
            // By its own bytes (review 2, S5-7); `EEXIST` for an anchor that is there.
            LaneTreeGate.makeDirectories(anchor.path)
        }
        let walk = LaneTreeGate.rootWalk(from: anchor, to: treeRoot)
        treeAnchor = walk.anchor
        rootWalk = walk.components
        unanchoredReason = walk.unanchored
        var reserved = reservedPrefixes.filter { !$0.isEmpty }
        var rootLane = false
        if case .projectRoot = subject {
            reserved.insert([HydrangeaProtectedNames.nucleicDirectory], at: 0)
            rootLane = true
        }
        isRootLane = rootLane
        self.reservedPrefixes = reserved
        let fm = FileManager.default
        // H3: the root is made by the gate's walk from the anchor (`mkdirat`, never through a link below it).
        let gate = LaneTreeGate(
            root: treeRoot, anchor: walk.anchor, walk: walk.components, reserved: reserved, base: fileSystem,
            unanchored: walk.unanchored, nucleicAnyDepth: rootLane)
        do {
            try gate.createRoot()
        } catch let refusal as LaneRootRefusal {
            laneReplicaLog.warning(
                "LANEAPPLY \(HydrangeaPathBytes.printable(treeRoot.path), privacy: .public): \(refusal.description, privacy: .public); nothing of this lane is written until that is resolved")
        } catch {
            // As before (`try?`): the first apply meets the failure and blocks on it.
        }
        // h3-sdk-int-4 (assigned correction one): the volume asked once, through the root's descriptor as the walk opens
        // it, after the root is made; a root not reached so (a link, unanchored, the tests' seam) folds.
        // h3-sdk-fix-8 (S7-9): the forced answer exists in DEBUG builds only (a release build asks the volume whatever
        // a caller passes; the parameter stays so that the signature, which is `package`, is one in every build).
        #if DEBUG
        self.volumeFoldsCase = volumeFoldsCase ?? gate.rootFoldsLetterCase()
        #else
        self.volumeFoldsCase = gate.rootFoldsLetterCase()
        #endif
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
        // h3-sdk-fix-4-p1 (review 2, S3-A): entries an older version took under names the gate's rule now refuses
        // (`.GIT/…`, `.git./…`, `git~1/…`, a nested gitfile): dropped from the list once, the disk untouched (on a
        // folding disk `.GIT/config` IS `.git/config`), and said once. They were held again at every start before.
        let refusedNames = state.entries.keys.filter { LaneTreeGate.components($0) == nil }.sorted()
        if !refusedNames.isEmpty {
            for path in refusedNames { state.entries[path] = nil }
            let dropped = Set(refusedNames)
            state.partialPaths.removeAll { dropped.contains($0) }
            state.seededPaths?.removeAll { dropped.contains($0) }
            let shown = refusedNames.prefix(3).map { HydrangeaPathBytes.printable($0) }.joined(separator: ", ")
            laneReplicaLog.warning(
                "LANEAPPLY \(HydrangeaPathBytes.printable(treeRoot.path), privacy: .public): dropped \(refusedNames.count, privacy: .public) entr(ies) whose names no lane path may have, the disk untouched: \(shown, privacy: .public)\(refusedNames.count > 3 ? ", …" : "", privacy: .public)")
            persist()
        }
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
                LaneTreeGate.components(path) != nil
            else { return true }
            return isUnmodified(path, known: entry, seeded: false)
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
        // H3: through the tree gate. A refused path (a name no lane path may have, or a link on the way) is `.foreign`:
        // never looked at, so never adopted.
        let tree = self.tree
        let status: LaneFileStatus
        do {
            status = try tree.status(path)
        } catch let failure as LaneFileError where failure.code == ENOENT || failure.code == ENOTDIR {
            return .absent
        } catch {
            return .foreign
        }
        switch status.kind {
        case .directory, .other: return .foreign
        case .symlink:
            // The link's own text, as the capture records it; its target is never resolved.
            guard let target = try? tree.linkTarget(path) else { return .foreign }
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
            let digest = try? tree.digest(path)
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
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
            else { continue }
            let full = url.standardizedFileURL.path
            // h3-sdk-fix-4-p1: a byte prefix, not `String.hasPrefix` (clusters, canonical equivalence).
            if let below = HydrangeaPathBytes.relative(full, below: root.path), !below.isEmpty { paths.append(below) }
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
        // h3-sdk-fix-10 (R9-1, H3-D234): a path a rollback or an undo could not put back ("not restored") is dirty
        // whatever the entries say: the owner's listing writes it, or removes it when the listing lacks it.
        let notRestored = Set(
            state.partialPaths.filter {
                LaneReplica.PartialKind.of(
                    $0, in: state.entries, held: state.pendingReconcile?.records[$0] != nil) == .notRestored
            })
        let removals = Set(state.entries.keys).union(notRestored).sorted().filter { pending.entries[$0] == nil }
        let writes = pending.entries.keys.sorted().filter { path in
            if notRestored.contains(path) { return true }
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
            // h3-sdk-fix-4-p1 (review 2, section 3): a byte prefix (a `/` merged with a mark is still a cut there).
            if removed.contains(where: { HydrangeaPathBytes.isStrictlyInside($0, path) }) { emptied.insert(path) }
            changing.append(path)
        }
        // Everything in the way is found before anything is copied.
        // H3: a path the tree gate refuses is not backed up and blocks nothing: the second phase holds it (`remove`,
        // `apply`), as pending reconcile, and never changes it.
        var refused: Set<String> = []
        // H3 (h3-lane-fix-1): a lane whose folder is reached through a link blocks the reset, with that as its reason.
        if let first = changing.first, let root = tree.rootRefusal() {
            throw PathFailure(path: first, error: root)
        }
        for path in changing {
            do {
                _ = try inspect(path)
            } catch LaneBackupError.directoryInTheWay where emptied.contains(path) {
                continue
            } catch is LaneTreeRefusal {
                refused.insert(path)
            } catch {
                throw PathFailure(path: path, error: error)
            }
        }
        var prepared: [String: LanePrepared] = [:]
        for path in changing where !emptied.contains(path) && !refused.contains(path) {
            do {
                prepared[path] = try backUp(path)
            } catch is LaneTreeRefusal {
                continue
            } catch {
                throw PathFailure(path: path, error: error)
            }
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
    ///
    /// h3-sdk-fix-9 (review sdk-5, S8-3, S8-8): a path is recorded as restored only when the disk holds what the
    /// checkpoint's record says. A removal that left something, a file that could not be written back and a link that
    /// could not be made back are all the same outcome (`RestoreOutcome`): the path is left out of `restored`, it is
    /// named in `partialPaths` (kind `PartialKind.notRestored`, read "not restored"), so `HydrangeaLaneAdoption`
    /// refuses, undoes the rollback and the tip goes back; `state.entries` says what the disk holds there (the entry
    /// as it was when nothing at the path changed; none when the path was cleared and nothing could be put back).
    public func rollBack() -> LaneRollback? {
        guard let journal, pendingReset == nil, let checkpoint = state.checkpoint,
            let segment = checkpoint.journalSegment
        else { return nil }
        let plan = journal.restorePlan(to: segment)
        let redo = stateRoot.appendingPathComponent("redo-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: redo, withIntermediateDirectories: true)
        let saved = state
        let tipJournal = LaneUndoJournal(directory: redo)
        let tree = self.tree
        var left: Set<String> = []
        for record in plan {
            // H3: the tip's bytes are read through the tree gate, never by path.
            tipJournal.preserve(
                record.path, entry: state.entries[record.path], bytes: { tree.contents(record.path) })
            if restore(record, from: journal, doing: "rollback") != .restored { left.insert(record.path) }
        }
        state.partialPaths = state.entries.filter { $0.value.kind == .file && $0.value.chunks == nil }
            .keys.sorted()
        // h3-sdk-fix-8 (S7-6), h3-sdk-fix-9 (S8-3): a path that was not put back as its record says (a removal that
        // left something, a write or a link that failed) is not restored: it is held as partial (the lane does not
        // have it as the checkpoint had it), so `HydrangeaLaneAdoption` refuses with `partialPaths`, undoes the rollback
        // and the tip goes back; `restored` names only what was restored.
        if !left.isEmpty { state.partialPaths = Set(state.partialPaths).union(left).sorted() }
        state.appliedOpSeq = checkpoint.laneOpSeq
        if let base = checkpoint.base { state.base = base }
        pendingOps.removeAll()
        pendingFences.removeAll()
        persist()
        return LaneRollback(restored: plan.map(\.path).filter { !left.contains($0) }, redo: redo, state: saved)
    }

    /// Puts back the tip a `rollBack()` replaced: an aborted adoption leaves the lane as it was.
    ///
    /// h3-sdk-fix-9 (review sdk-5, S8-3): the state goes back to the tip's, except at a path the tip could not be put
    /// back at (the same outcomes as in `rollBack()`): that path is named in `partialPaths` ("not restored"), and its
    /// entry is dropped when the path was cleared and nothing could be put back, so the state never claims the tip's
    /// version where the disk does not hold it. An adoption at the tip is then refused until a reset (which recomputes
    /// `partialPaths` and writes the owner's version) or an op at the path puts it right; a later rollback handles the
    /// path again (the tip's journal saved exactly the checkpoint's plan, so the path is in it).
    ///
    /// h3-sdk-fix-10 (R9-1, H3-D234): at a path left in place, `state.entries` takes the entry the ROLLBACK left there
    /// (what the disk holds after the rollback; none when the rollback cleared the path), not the tip's: the tip was not
    /// put back, so claiming it would claim content the disk does not hold. A reset then writes such a path (its kind is
    /// `.notRestored`; `finishReset`).
    public func undo(_ rollback: LaneRollback) {
        let tipJournal = LaneUndoJournal(directory: rollback.redo)
        var left: [String: RestoreOutcome] = [:]
        for record in tipJournal.restorePlan(to: 0) {
            let outcome = restore(record, from: tipJournal, doing: "undo")
            if outcome != .restored { left[record.path] = outcome }
        }
        let rolledBack = state.entries
        state = rollback.state
        for (path, outcome) in left where outcome == .clearedNotPutBack { state.entries[path] = nil }
        for (path, outcome) in left where outcome == .leftInPlace { state.entries[path] = rolledBack[path] }
        if !left.isEmpty { state.partialPaths = Set(state.partialPaths).union(left.keys).sorted() }
        persist()
        try? FileManager.default.removeItem(at: rollback.redo)
    }

    /// Forgets a rollback's saved tip once the adoption it served committed.
    public func commit(_ rollback: LaneRollback) {
        try? FileManager.default.removeItem(at: rollback.redo)
    }

    /// h3-sdk-fix-9 (review sdk-5, S8-8): the two kinds of path `LaneReplicaState.partialPaths` names, each with its
    /// own reason text (`LaneReplicaState.partialReasons`). Derived from `entries`, never stored, so `lane.json` is
    /// unchanged: a path is held by digest only exactly when its entry is a file with no chunk list (the rule every
    /// other writer of `partialPaths` follows); any other path there was left by a rollback or an undo. A path that is
    /// both (the tip held it by digest only, and it could not be put back) reads as held by digest.
    /// h3-sdk-int-7 (class P): except where a non-destructive replica HELD the digest-only write: a reset takes
    /// `partialPaths` from the owner's entries but keeps the disk's pre-image in `entries` for a held path
    /// (`newlyPending`), so such a path has a pending-reconcile record (`held`) and reads as round 8 read it (the
    /// pre-image's `partialReason`, "oversized" when there is none), never "not restored".
    enum PartialKind: Equatable, Sendable {
        /// D13: the lane holds the path by digest only; the text is `partialReason` ("unavailable" or "oversized").
        case heldByDigest(String)
        /// A rollback or an undo could not put the path back as its record says (`RestoreOutcome`).
        case notRestored

        static func of(_ path: String, in entries: [String: LaneEntry], held: Bool = false) -> PartialKind {
            if let entry = entries[path], entry.kind == .file, entry.chunks == nil {
                return .heldByDigest(LaneReplica.partialReason(entry))
            }
            guard held else { return .notRestored }
            return .heldByDigest(entries[path].map(LaneReplica.partialReason) ?? "oversized")
        }

        var reason: String {
            switch self {
            case .heldByDigest(let text): return text
            case .notRestored: return "not restored"
            }
        }
    }

    /// h3-sdk-fix-9 (review sdk-5, S8-3): what `restore` left at one path.
    enum RestoreOutcome: Equatable, Sendable {
        /// The disk holds what the record says, and `state.entries` records it.
        case restored
        /// Nothing at the path changed, or only part of what stood there was removed (a removal that left something,
        /// a file that could not be written back): `state.entries` keeps what it said.
        case leftInPlace
        /// The path was cleared and its link could not be made back: the disk holds nothing there, and
        /// `state.entries` holds no entry for it.
        case clearedNotPutBack
    }

    /// H3: every change a rollback makes goes through the tree gate: a removal never follows a link (a subtree is
    /// emptied through descriptors, a link unlinked as itself), a link is made as an object, and a file is written
    /// through a temp file and `renameat`, which replaces a link planted at the path and never writes through it. A
    /// path whose directory components hold a link is left as it is.
    ///
    /// h3-sdk-fix-8 (S7-6): when the removal at the path left something (an entry that cannot be removed; the walk
    /// removes everything else first), nothing is recorded for the path (`state.entries[path]` stays as it was: the
    /// path is NOT recorded as restored), no link is made over what is left, and a warning says why. h3-sdk-fix-9
    /// (S8-3): the same for a file whose write fails (`leftInPlace`: the write goes through a temp file and a rename,
    /// so what stood at the path is still there) and for a link that cannot be made after the path was cleared
    /// (`clearedNotPutBack`: the entry is dropped, since nothing is there). A write or a link the gate refuses (a link
    /// at a directory component) is such a failure too: the disk does not hold what the record says. A REMOVAL the
    /// gate refuses still counts as done, as before: nothing of the lane's is at a path below a link. The caller marks
    /// every path that was not restored as partial. `doing` names the caller in the warning ("rollback", "undo").
    private func restore(
        _ record: LaneUndoJournal.Record, from journal: LaneUndoJournal, doing: String
    ) -> RestoreOutcome {
        let tree = self.tree
        guard LaneTreeGate.components(record.path) != nil else { return .restored }
        guard let entry = record.entry else {
            guard removeLeavingNothing(record.path, doing: doing) else { return .leftInPlace }
            prune(above: record.path)
            state.entries[record.path] = nil
            return .restored
        }
        switch entry.kind {
        case .symlink:
            guard removeLeavingNothing(record.path, doing: doing) else { return .leftInPlace }
            let made = putBack(record.path, doing: doing, what: "make the link") {
                try tree.createSymbolicLink(record.path, target: entry.target ?? "")
            }
            guard made else {
                state.entries[record.path] = nil
                return .clearedNotPutBack
            }
        case .file:
            if let data = journal.bytes(of: record) {
                let written = putBack(record.path, doing: doing, what: "write the file") {
                    try self.writeFile(data, to: record.path, executable: entry.executable)
                }
                guard written else { return .leftInPlace }
            } else {
                guard removeLeavingNothing(record.path, doing: doing) else { return .leftInPlace }
            }
        }
        state.entries[record.path] = entry
        return .restored
    }

    /// h3-sdk-fix-9 (S8-3): runs `change` (a write or a link a rollback or an undo puts back); false, with a warning,
    /// when it threw anything (an errno on the disk, or a gate refusal: either way the disk does not hold it).
    private func putBack(_ path: String, doing: String, what: String, _ change: () throws -> Void) -> Bool {
        do {
            try change()
            return true
        } catch {
            let reason: String
            if let failure = error as? LaneFileError {
                reason = String(cString: strerror(failure.code))
            } else {
                reason = HydrangeaPathBytes.printable("\(error)")
            }
            laneReplicaLog.warning(
                "LANEROLLBACK \(HydrangeaPathBytes.printable(self.treeRoot.path), privacy: .public) (\(doing, privacy: .public)): could not \(what, privacy: .public) at \(HydrangeaPathBytes.printable(path), privacy: .public) (\(reason, privacy: .public)); the path is not recorded as restored")
            return false
        }
    }

    /// h3-sdk-fix-8 (S7-6): `tree.removeTree(path)`; false, with a warning, when it failed on the disk (an errno of the
    /// walk: something it could not remove, a descriptor it could not open). A path the gate refuses (a link above it)
    /// is left as it is and counts as done, as before: nothing of the lane's is there. `doing`: the caller, for the
    /// warning (h3-sdk-fix-9).
    private func removeLeavingNothing(_ path: String, doing: String) -> Bool {
        do {
            try tree.removeTree(path)
            return true
        } catch let failure as LaneFileError {
            laneReplicaLog.warning(
                "LANEROLLBACK \(HydrangeaPathBytes.printable(self.treeRoot.path), privacy: .public) (\(doing, privacy: .public)): could not remove \(HydrangeaPathBytes.printable(path), privacy: .public) (\(String(cString: strerror(failure.code)), privacy: .public)); the rest of it was removed and the path is not recorded as restored")
            return false
        } catch {
            return true
        }
    }

    // MARK: - Apply

    /// `blocked`: the apply was deferred (D6), nothing at the path changed, and the caller holds
    /// the cursor before it.
    private enum ApplyResult { case applied(Int), missing([String]), blocked(LaneApplyBlock) }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): `applyGated`, with the folded index of the entries' keys kept current. An op
    /// that names paths (a write, a link, a delete, a rename) changes `state.entries` at those paths only (every branch
    /// of `applyGated` and what it calls: `holdWrite`, `holdRemoval`, `park`, `adoptRename`, `remove`,
    /// `dropRefusedName`), so the index, current before the op (built here, or by the guard in `refusal(of:)`), is
    /// patched for those paths and is current again. Any other change of the state (a reset, a seed, a rollback, a
    /// base) leaves it stale, and the next guard rebuilds it once (one fold per entry). A frame of N ops thus costs N
    /// patches, not N rebuilds.
    private func apply(_ op: LaneOp) -> ApplyResult {
        let named = op.paths
        if !named.isEmpty { ensureEntryFolds() }
        let result = applyGated(op)
        if !named.isEmpty { patchEntryFolds(named) }
        return result
    }

    private func applyGated(_ op: LaneOp) -> ApplyResult {
        // H3: a tree path the gate refuses (a name no lane path may have, or a link at a directory component on this
        // disk now) is never applied, looked at or backed up: held as pending reconcile and consumed (`refusal(of:)`).
        if let refused = refusal(of: op) { return refused }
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
            // `size` is the sender's word: a hint clamped to the lane's file cap, never `Int(size)`,
            // which trapped above `Int.max` and reserved whatever a hostile op named.
            var data = Data(capacity: Int(min(size, LaneCapturer.defaultMaxFileBytes)))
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
            do { try prepare(path) } catch { return failed(path, error, .overwrite, intended: digest) }
            do {
                try writeFile(data, to: path, executable: executable)
            } catch {
                return failed(path, error, .overwrite, intended: digest)
            }
            state.entries[path] = entry
            state.partialPaths.removeAll { $0 == path }
            resolvePending(path)
            touched[path] = digest
            return .applied(1)
        case .symlink(let path, let target):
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
            do { try prepare(path) } catch { return failed(path, error, .overwrite, intended: linked.digest) }
            // H3: made as an object (`symlinkat` beside the path, then `renameat` over it), never followed.
            do {
                try tree.createSymbolicLink(path, target: target)
            } catch {
                return failed(path, error, .overwrite, intended: linked.digest)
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
            guard let entry = state.entries[from] else { return .applied(0) }
            if options.followerPolicy == .nonDestructive,
                holdRename(from: from, to: to, entry: entry)
            {
                return .applied(0)
            }
            // H3: "is the source there" is the gate's no-follow look (a link counts as itself, whatever it points at).
            if options.parkRoot != nil,
                collides(from, with: nil) || collides(to, with: entry) || occupant(from) == nil
            {
                return adoptRename(from: from, to: to, entry: entry)
            }
            func stopped(_ path: String, _ error: Error) -> ApplyResult {
                if let refusal = error as? LaneTreeRefusal {
                    return refuseRename(refusal, from: from, to: to, intended: entry.digest)
                }
                return .blocked(blockedApply(path, error))
            }
            do { try prepare(from) } catch { return stopped(from, error) }
            do { try prepare(to) } catch { return stopped(to, error) }
            do {
                // H3: `renameat` between the two parents' descriptors; the destination's missing directories are
                // made with `mkdirat`, never through a link.
                try tree.rename(from, to: to)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                // The source is gone already: nothing here to lose, and no retry would bring it
                // back (the next fence's tree check finds the difference).
                return .applied(0)
            } catch {
                return stopped(from, error)
            }
            state.entries[from] = nil
            state.entries[to] = entry
            touched[from] = .some(nil)
            touched[to] = entry.digest
            prune(above: from)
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
        // H3: the pre-image's bytes come through the tree gate (no link followed, the last component included).
        let tree = self.tree
        journal?.preserve(path, entry: state.entries[path], bytes: { tree.contents(path) })
        return prepared
    }

    /// What is at `path` before it changes: nil when nothing is. Throws when it cannot be looked
    /// at, when something other than a file or a symlink stands there, or when its bytes are in
    /// the cloud and a backup would have to read them.
    private func inspect(_ path: String) throws -> LaneFileStatus? {
        // H3: `fstatat` with no follow, relative to the parent the gate's walk opened; a refusal is thrown as itself,
        // so the caller holds the op instead of blocking on it.
        let status: LaneFileStatus
        do {
            status = try tree.status(path)
        } catch let failure as LaneFileError where failure.code == ENOENT || failure.code == ENOTDIR {
            return nil
        } catch let refusal as LaneTreeRefusal {
            throw refusal
        } catch let root as LaneRootRefusal {
            // A link appeared above the root since the op was checked: blocks with its own reason.
            throw root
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
        guard let backupRoot = options.backupRoot else {
            return LanePrepared(status: status)
        }
        let tree = self.tree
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
                    target = try tree.linkTarget(path)
                } catch let refusal as LaneTreeRefusal {
                    throw refusal
                } catch {
                    throw LaneBackupError.unreadable((error as? LaneFileError)?.code ?? EIO)
                }
                localDigest = HydrangeaLaneKey.digest(Data(target.utf8))
                if !differs, let known { differs = known.kind != .symlink || known.target != target }
            } else if status.size <= maxDigestBytes {
                let digest = try tree.digest(path)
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
        // H3: the copy's source reads (`lstat`, `readlink`, `open` of `<treeRoot>/<path>`) go through the gate.
        let record = try LaneBackup.preserve(
            path: path, from: treeRoot, into: backupRoot, opSeq: applyingOpSeq,
            fileSystem: tree.backupFiles(backupRoot: backupRoot))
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

    /// What is at `path` now, a symlink (even a dangling one) as itself; nil when nothing is. Read
    /// from the disk, never from `state.entries`. H3: through the tree gate (`fstatat`, no follow);
    /// a path it refuses has nothing there as far as the replica looks.
    private func occupant(_ path: String) -> Occupant? {
        guard let status = try? tree.status(path) else { return nil }
        switch status.kind {
        case .symlink: return .symlink
        case .directory: return .directory
        case .regular, .other: return .file
        }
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
        guard occupant(path) != nil else { return false }
        let local = operation == .digestOnly ? nil : localVersion(path)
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
                unmodified = isUnmodified(
                    path, known: state.entries[path], seeded: seededPath(path))
            }
            guard unmodified else {
                hold(
                    path, operation, intended: entry.digest,
                    reason: "lane wrote a path whose local copy was edited; local copy kept",
                    cause: .localEdit)
                return true
            }
            guard backUpPreImage(path) else {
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
            !isUnmodified(path, known: state.entries[path], seeded: seededPath(path))
        {
            markUnwritten(path)
        }
        return true
    }

    private func seededPath(_ path: String) -> Bool { state.seededPaths?.contains(path) == true }

    /// Whether what is at `path` is exactly what the replica last put there: a file or symlink of the
    /// recorded kind and digest, not a path the replica only read off the disk at seed time. The
    /// file is hashed as a stream, never loaded whole; one over the capture size limit or of a
    /// different size than recorded is "different" without being read. H3: through the tree gate;
    /// a link's digest is its own text's, as the capture records it, never its target's bytes.
    private func isUnmodified(_ path: String, known: LaneEntry?, seeded: Bool) -> Bool {
        guard !seeded, let known else { return false }
        let tree = self.tree
        guard let status = try? tree.status(path) else { return false }
        if status.kind == .symlink {
            guard let target = try? tree.linkTarget(path) else { return false }
            return known.kind == .symlink
                && HydrangeaLaneKey.digest(Data(target.utf8)) == known.digest
        }
        guard known.kind == .file, known.size <= LaneCapturer.defaultMaxFileBytes,
            status.kind == .regular, status.size == known.size
        else { return false }
        guard known.size > 0 else { return HydrangeaLaneKey.digest(Data()) == known.digest }
        guard let digest = try? tree.digest(path) else { return false }
        return digest == known.digest
    }

    /// Copies the pre-image of `path` under the backup root through `LaneBackup` (a verified copy
    /// in its own `<ms>-<opSeq>-<uuid8>/<path>` directory, so two pre-images of one path are both
    /// kept), unconditionally: `prepare` skips a copy that matches what the replica wrote, which is
    /// exactly the case this rule overwrites. False when there is no backup root or the copy did
    /// not verify, so the caller does not overwrite.
    private func backUpPreImage(_ path: String) -> Bool {
        guard let backupRoot = options.backupRoot,
            (try? LaneBackup.preserve(
                path: path, from: treeRoot, into: backupRoot, opSeq: applyingOpSeq,
                fileSystem: tree.backupFiles(backupRoot: backupRoot))) != nil
        else { return false }
        backedUp.append(path)
        return true
    }

    /// A removal of `path`. True: it exists locally and is parked. False: nothing there to
    /// remove, so only the replica's bookkeeping is cleared (no pruning, no disk write).
    private func holdRemoval(_ path: String, operation: PendingReconcile.Operation) -> Bool {
        if occupant(path) != nil {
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
        guard occupant(from) != nil else { return false }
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
        guard options.parkRoot != nil, LaneTreeGate.components(path) != nil else { return false }
        let local = localVersion(path)
        func same(_ entry: LaneEntry?) -> Bool {
            guard let local else { return entry == nil }
            guard let entry else { return false }
            return local.kind == entry.kind && local.digest == entry.digest
        }
        return !same(state.entries[path]) && !same(lane)
    }

    /// The kind and digest of what is at `path` now (a symlink's target, not what it points at);
    /// nil when nothing is, or nothing readable. H3: through the tree gate, the file hashed as a
    /// stream (the digest of the whole bytes, as before).
    private func localVersion(_ path: String) -> (kind: LaneEntry.Kind, digest: String)? {
        let tree = self.tree
        guard let status = try? tree.status(path) else { return nil }
        switch status.kind {
        case .symlink:
            guard let target = try? tree.linkTarget(path) else { return nil }
            return (.symlink, HydrangeaLaneKey.digest(Data(target.utf8)))
        case .regular:
            guard let digest = try? tree.digest(path) else { return nil }
            return (.file, digest)
        case .directory, .other:
            return nil
        }
    }

    /// Leaves the tree's version of `path` where it is, adopts the lane's entry as the baseline, and
    /// sets the lane's version aside under `<parkRoot>/<stamp>/<path>` through a temp file and a
    /// rename, so an aside copy is whole or absent.
    private func park(_ path: String, entry: LaneEntry?, data: Data?) {
        var aside: String?
        if let parkRoot = options.parkRoot, let entry {
            let stamp = "\(Int(Date().timeIntervalSince1970 * 1000))-\(applyingOpSeq)"
            // H3: the aside copy goes through a gate rooted at `<parkRoot>/<stamp>`: a link an earlier park of the same
            // stamp made (a reset parking `l -> /elsewhere`, then `l/x`) is never written through.
            if LaneTreeGate.components(path) != nil {
                let stampRoot = parkRoot.appendingPathComponent(stamp)
                try? FileManager.default.createDirectory(at: stampRoot, withIntermediateDirectories: true)
                let stampTree = LaneTreeGate(root: stampRoot, base: LiveLaneFileSystem())
                var made = false
                switch entry.kind {
                case .symlink:
                    made = (try? stampTree.createSymbolicLink(path, target: entry.target ?? "")) != nil
                case .file:
                    if let data {
                        made = (try? stampTree.writeFile(
                            path, contents: data, permissions: entry.executable ? 0o755 : 0o644)) != nil
                    }
                }
                if made { aside = "\(stamp)/\(path)" }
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
            // H3: the source's bytes through the tree gate (a link at the source is not read through).
            if let bytes = tree.contents(from), HydrangeaLaneKey.digest(bytes) == entry.digest
            {
                data = bytes
            } else {
                let lacking = chunks.filter { !cache.contains($0) }
                guard lacking.isEmpty else { return .missing(lacking) }
                // A hint clamped to the lane's file cap: `entry.size` is the sender's word.
                var joined = Data(
                    capacity: Int(min(entry.size, LaneCapturer.defaultMaxFileBytes)))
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
            if let refusal = tree.refusal(to) {
                return refuse(refusal, to, .overwrite, intended: entry.digest)
            }
            do { try prepare(to) } catch { return failed(to, error, .overwrite, intended: entry.digest) }
            do {
                try writeFile(data, to: to, executable: entry.executable)
            } catch {
                return failed(to, error, .overwrite, intended: entry.digest)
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
    /// A rename never leaves a half-written file at `path`, and replaces a symlink rather than
    /// writing through it. H3: both relative to the parent's descriptor the gate's walk opened
    /// (missing directories made with `mkdirat`); a link at a directory component is a refusal.
    private func writeFile(_ data: Data, to path: String, executable: Bool) throws {
        try tree.writeFile(path, contents: data, permissions: executable ? 0o755 : 0o644)
    }

    /// Removes `path` (a file or a symlink: never recursively). Returns the block when it could
    /// not: the pre-image could not be backed up, a directory or something else not a file stands
    /// there, or the unlink failed. Nothing changed then, `entries` included.
    @discardableResult
    private func remove(_ path: String, reason: PendingReconcile.Operation = .delete)
        -> LaneApplyBlock?
    {
        // H3: a path the gate refuses is held, never looked at or removed (a reset's omissions come
        // here without passing `apply`). A lane whose folder is reached through a link blocks.
        if let root = tree.rootRefusal() { return blockedApply(path, root) }
        if let refusal = tree.refusal(path) {
            // h3-sdk-fix-4-p1 (review 2, S3-A): a refused NAME (an entry an older version took) leaves the list once,
            // the disk untouched; the reset then completes without it instead of putting its pre-image back.
            if refusal.kind == .name {
                _ = dropRefusedName(path)
                return nil
            }
            refuse(refusal, path, reason, intended: nil)
            return nil
        }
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
        do {
            prepared = try prepare(path)
        } catch let refusal as LaneTreeRefusal {
            refuse(refusal, path, reason, intended: nil)
            return nil
        } catch {
            return blockedApply(path, error)
        }
        if prepared.status != nil {
            do {
                // H3: `unlinkat` in the parent the gate's walk opened: a link is removed as itself.
                try tree.unlink(path)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                // Gone since it was looked at: what the removal wanted.
            } catch let refusal as LaneTreeRefusal {
                refuse(refusal, path, reason, intended: nil)
                return nil
            } catch {
                return blockedApply(path, error)
            }
            touched[path] = .some(nil)
        }
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        prune(above: path)
        return nil
    }

    /// Removes directories a removal of `path` left empty, up to the lane root. H3: each one with
    /// `unlinkat(AT_REMOVEDIR)` in its parent's descriptor, which removes only an empty directory and
    /// never a link (nor what one points at); the first that is not removed ends it.
    private func prune(above path: String) {
        tree.removeEmptyParents(of: path)
    }

    // MARK: - H3: the tree gate

    /// The one gate every access of the tree goes through (`LaneTreeGate`): from the anchor, down to the root and on.
    private var tree: LaneTreeGate {
        LaneTreeGate(
            root: treeRoot, anchor: treeAnchor, walk: rootWalk, reserved: reservedPrefixes, base: fileSystem,
            unanchored: unanchoredReason, nucleicAnyDepth: isRootLane)
    }

    /// H3 (h3-lane-fix-1): the anchor a lane rooted at `treeRoot` is reached from: the follower's own `checkout`
    /// when `treeRoot` lies below it or is it, else the node's own directory (`nodeRoot`) likewise, compared by
    /// standardized path; else the configured base of the lanes, as the lane's path shows it (the parent of `.lanes`
    /// for `<base>/.lanes/<id>`, the parent for `<base>/<slug>`). Lexical: a spelling of the root through a link above
    /// a candidate does not count as below it, and the base is then the anchor.
    ///
    /// h3-sdk-fix-4-p1 (review 2, S2-D): "below" is `LaneTreeGate.relation`: by lexical bytes first, else by the
    /// identity of the folders (a checkout spelled through `/private`, in another case or normal form, or through a
    /// symlinked project folder is still the anchor, and the walk below it follows no link). The base fall-back is cut
    /// at bytes (`HydrangeaPathBytes`), never by `URL`'s cluster-based path API.
    ///
    /// h3-sdk-fix-5-q1 (review sdk-2, B-1): the identity search runs over the prefixes of the lane's LEXICAL base only
    /// (`LaneTreeGate.laneBase`), never at or below the lane's own components (`.lanes/<id>`, `<slug>`): a link planted
    /// at `<base>/.lanes/<id>` (or `<base>/.lanes`, or a staged `<base>/<slug>`) pointing at the checkout or at the
    /// node's directory no longer makes that folder the anchor with an empty walk. The lane then falls back to its base
    /// as the anchor, and its walk meets the link (a `LaneRootRefusal`: the whole lane blocks with the reason).
    package static func anchor(for treeRoot: URL, checkout: String?, nodeRoot: URL?) -> URL {
        let root = HydrangeaPathBytes.lexical(treeRoot.path) ?? treeRoot.path
        let base = LaneTreeGate.laneBase(of: root)
        let candidates = [checkout.map { URL(fileURLWithPath: $0) }, nodeRoot].compactMap { $0 }
        for candidate in candidates
        where LaneTreeGate.relation(of: root, to: candidate.path, identityWithin: base) != nil {
            return candidate.standardizedFileURL
        }
        // h3-sdk-fix-6-r1 (review sdk-3, F-8): a tree that IS the checkout, spelled through the user's own link (a lease
        // whose `wanted.tree` and `wanted.repo` differ in spelling): the checkout, with nothing to walk below it
        // (`LaneTreeGate.isUsersSpelling`, which tells it from a link an agent or a peer could have made).
        if let checkout,
            LaneTreeGate.isUsersSpelling(of: checkout, root: root, outside: nodeRoot.map { [$0.path] } ?? [])
        {
            return URL(fileURLWithPath: checkout).standardizedFileURL
        }
        return URL(fileURLWithPath: base)
    }

    /// h3-sdk-fix-4-p1 (review 2, S1-A): this lane's folder, reached by the SAME walk every access of its tree takes
    /// (its anchor, the components down to it, its refusal when it is not below the anchor), for the node's own
    /// operations on the folder (attach, move, set aside, remove, the seed's listing).
    package var folder: LaneFolder {
        LaneFolder(
            root: treeRoot,
            gate: LaneTreeGate(
                root: treeRoot, anchor: treeAnchor, walk: rootWalk, reserved: [], base: LiveLaneFileSystem(),
                unanchored: unanchoredReason))
    }

    /// H3: the refusal `op`'s tree paths meet, as an apply result: nothing is applied, looked at or
    /// backed up; the op is held as pending reconcile (the operator's view and the node's log show
    /// it, its reason naming the refusal) and consumed, so it is never retried. Nil when the gate
    /// lets every path of the op through. H3 (h3-lane-fix-1): a lane whose folder is reached through
    /// a link below its anchor blocks instead (D6, retried with each frame: the keepalive's 5 s), with
    /// the link's place as its reason, so the lane resumes by itself once the link is gone.
    private func refusal(of op: LaneOp) -> ApplyResult? {
        let tree = self.tree
        func rootBlocked(_ path: String) -> ApplyResult? {
            tree.rootRefusal().map { .blocked(blockedApply(path, $0)) }
        }
        // h3-sdk-fix-4-p1: names first (no disk), then the disk. A path that would make a proper ancestor of a reserved
        // folder a file or a link (S1-B), or that the lane holds already in other bytes (S2-A), is refused by name.
        func taking(_ path: String, renamedFrom source: String? = nil) -> LaneTreeRefusal? {
            if let ancestor = tree.reservedAncestor(path) { return ancestor }
            // A rename of a name onto its own other spelling frees the held key first: not a collision.
            if let held = equivalentEntryKey(path), !(source.map { HydrangeaPathBytes.same($0, held) } ?? false) {
                return LaneTreeRefusal.collision(path, with: held)
            }
            return nil
        }
        // h3-sdk-fix-5-q1 (review sdk-2, B-3): a path that FREES a name (a delete, a rename's source) and that the lane
        // holds in other bytes is held the same way: `entries[path]` would find the other spelling's entry (a `String`
        // key), so a delete removed a file the lane never wrote and dropped the lane's own entry, and a rename moved the
        // wrong file under the held entry's digest.
        func freeing(_ path: String) -> LaneTreeRefusal? {
            equivalentEntryKey(path).map { LaneTreeRefusal.collision(path, with: $0) }
        }
        switch op {
        case .write(let path, _, _, let digest, _):
            if let blocked = rootBlocked(path) { return blocked }
            return (taking(path) ?? tree.refusal(path)).map { refuse($0, path, .overwrite, intended: digest) }
        case .symlink(let path, let target):
            if let blocked = rootBlocked(path) { return blocked }
            // Review S5-4: `symlinkat` would cut the text at a NUL, while the entry kept all of it.
            let refused: LaneTreeRefusal? = target.utf8.contains(0)
                ? LaneTreeRefusal.target(path) : (taking(path) ?? tree.refusal(path))
            return refused.map {
                refuse($0, path, .overwrite, intended: HydrangeaLaneKey.digest(Data(target.utf8)))
            }
        case .delete(let path):
            if let blocked = rootBlocked(path) { return blocked }
            // Names first (no disk), as for a write: before `dropRefusedName`, whose `entries[path]` would find the
            // other spelling too.
            if let collision = freeing(path) { return refuse(collision, path, .delete, intended: nil) }
            guard let refusal = tree.refusal(path) else { return nil }
            // h3-sdk-fix-4-p1 (review 2, S3-A): a delete of an entry held under a name the rule refuses drops the entry
            // once, touching nothing; it is never held again.
            if refusal.kind == .name { return dropRefusedName(path) }
            return refuse(refusal, path, .delete, intended: nil)
        case .rename(let from, let to):
            if let blocked = rootBlocked(from) { return blocked }
            // A reserved folder's ancestor is never moved, nor anything moved onto it (S1-B).
            guard let refusal = tree.reservedAncestor(from) ?? freeing(from) ?? taking(to, renamedFrom: from)
                ?? tree.refusal(from) ?? tree.refusal(to)
            else { return nil }
            // A source held in other bytes names no entry of its own: no digest is claimed for the target.
            let intended = equivalentEntryKey(from) == nil ? state.entries[from]?.digest : nil
            return refuseRename(refusal, from: from, to: to, intended: intended)
        default:
            return nil
        }
    }

    /// h3-sdk-fix-4-p1 (review 2, S2-A): a key of `state.entries` that is the same name as `path` once folded but
    /// differs from it in bytes; nil when the table holds no such key (its own bytes alone are no collision). `entries`
    /// is keyed by `String` in `lane.json` (a stored format kept as it is), which merges canonically equivalent
    /// spellings; the disk keeps two names.
    ///
    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): compared by the package's fold (`HydrangeaPathBytes.foldKey`: letter case
    /// and normal form, the fold the reserved-prefix rule uses), on EVERY platform: a follower cannot cheaply know what
    /// its volume folds, and on a folding one a delete or a write of `X/f` acts on the lane's own `x/f`. It compared
    /// `String`s (canonical equivalence only), so `X` and `x` never met. A held key in another letter case is returned
    /// even when the table also holds `path`'s own bytes (two such entries are one file on a folding disk).
    ///
    /// h3-sdk-int-4 (assigned correction one, replacing "on EVERY platform" above): by `entryKey`, which folds letter
    /// case only where the root's volume does (`volumeFoldsCase`); on a case-sensitive volume `Makefile` and
    /// `makefile` are two entries, as on its disk, and only another normal form of the same characters is held.
    private func equivalentEntryKey(_ path: String) -> String? {
        ensureEntryFolds()
        return entryFolds[entryKey(path)]?.first { !HydrangeaPathBytes.same($0, path) }
    }

    /// h3-sdk-int-4 (assigned correction one): the key guard's key of `path`: `HydrangeaPathBytes.foldKey` (letter
    /// case and normal form) on a volume that folds case, `HydrangeaPathBytes.canonicalKey` (normal form only)
    /// otherwise. Equal canonical keys give equal fold keys, so the normal-form guard holds on both.
    private func entryKey(_ path: String) -> String {
        volumeFoldsCase ? HydrangeaPathBytes.foldKey(path) : HydrangeaPathBytes.canonicalKey(path)
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): `entryFolds` rebuilt from `state.entries` when stale (one fold per key).
    private func ensureEntryFolds() {
        guard !entryFoldsCurrent else { return }
        var folds: [String: [String]] = [:]
        for key in state.entries.keys { folds[entryKey(key), default: []].append(key) }
        entryFolds = folds
        entryFoldsCurrent = true
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-7): `entryFolds` brought up to date for `paths`, the only keys of
    /// `state.entries` one op changed (`apply`): each fold's list keeps the keys the table still holds in their own
    /// bytes, plus the path when the table now holds it. Current afterwards; only called on an index that was current
    /// before the op (`apply` builds it first).
    private func patchEntryFolds(_ paths: [String]) {
        func held(_ key: String) -> Bool {
            guard let index = state.entries.index(forKey: key) else { return false }
            return HydrangeaPathBytes.same(state.entries.keys[index], key)
        }
        for path in paths {
            let fold = entryKey(path)
            var keys = (entryFolds[fold] ?? []).filter(held)
            if held(path), !keys.contains(where: { HydrangeaPathBytes.same($0, path) }) { keys.append(path) }
            entryFolds[fold] = keys.isEmpty ? nil : keys
        }
        entryFoldsCurrent = true
    }

    /// h3-sdk-fix-4-p1 (review 2, S3-A): an entry whose name the gate's rule refuses leaves the list, the disk
    /// untouched (on a folding disk it may BE `.git/…`), with one log line; nothing is held.
    private func dropRefusedName(_ path: String) -> ApplyResult {
        guard state.entries[path] != nil || state.partialPaths.contains(path) else { return .applied(0) }
        state.entries[path] = nil
        state.partialPaths.removeAll { $0 == path }
        laneReplicaLog.warning(
            "LANEAPPLY \(HydrangeaPathBytes.printable(self.treeRoot.path), privacy: .public): dropped the entry \(HydrangeaPathBytes.printable(path), privacy: .public), whose name no lane path may have; the disk untouched")
        return .applied(0)
    }

    /// H3: holds `path`'s op as refused by the gate and consumes it.
    @discardableResult
    private func refuse(
        _ refusal: LaneTreeRefusal, _ path: String, _ operation: PendingReconcile.Operation,
        intended: String?
    ) -> ApplyResult {
        noteRefusal(refusal)
        hold(path, operation, intended: intended, reason: Self.refusedReason(refusal))
        return .applied(0)
    }

    /// H3: a rename the gate refuses is held whole, source and target, as `holdRename` holds one.
    private func refuseRename(
        _ refusal: LaneTreeRefusal, from: String, to: String, intended: String?
    ) -> ApplyResult {
        noteRefusal(refusal)
        hold(from, .renameSource, intended: nil, reason: Self.refusedReason(refusal))
        hold(to, .renameTarget, intended: intended, reason: Self.refusedReason(refusal))
        return .applied(0)
    }

    /// H3: a change that failed: refused by the gate (a link appeared on the way since the op was
    /// checked) is held and consumed; any other failure blocks as before (D6).
    private func failed(
        _ path: String, _ error: Error, _ operation: PendingReconcile.Operation, intended: String?
    ) -> ApplyResult {
        if let refusal = error as? LaneTreeRefusal {
            return refuse(refusal, path, operation, intended: intended)
        }
        return .blocked(blockedApply(path, error))
    }

    private func noteRefusal(_ refusal: LaneTreeRefusal) {
        laneReplicaLog.warning(
            "LANEAPPLY \(HydrangeaPathBytes.printable(self.treeRoot.path), privacy: .public): op \(self.applyingOpSeq, privacy: .public) not applied: \(refusal.description, privacy: .public)")
    }

    private static func refusedReason(_ refusal: LaneTreeRefusal) -> String {
        "not applied: \(refusal.reason)"
    }

    /// A lane path as a file URL under the lane root; nil for anything that could escape it. H3:
    /// names only (`contained`); every access of the tree goes through the tree gate instead.
    func safeURL(_ path: String) -> URL? {
        Self.contained(path, in: treeRoot)
    }

    private func nativeURL(_ relativePath: String) -> URL? {
        Self.contained(relativePath, in: stateRoot.appendingPathComponent("native"))
    }

    /// `path` under `root`, by name only: nil for a name no lane path may have (H3: the tree gate's
    /// rule, `LaneTreeGate.components`: an empty, `.` or `..` component, a component a folding disk
    /// takes for `.git` (`HydrangeaProtectedNames`: any letter case, HFS+'s ignored code points,
    /// NTFS's trailing spaces and dots, a `:` stream, `git~1`), a NUL, a leading `/`). It looks at no
    /// disk: an access goes through the gate. A root lane's reserved prefixes (`.nucleic`) are the
    /// gate's per replica, not a name rule: this does not apply them.
    static func contained(_ path: String, in root: URL) -> URL? {
        guard LaneTreeGate.components(path) != nil else { return nil }
        return root.appendingPathComponent(path)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(state) else { return }
        try? data.write(to: stateRoot.appendingPathComponent("lane.json"), options: .atomic)
    }
}

// MARK: - H3: the replica tree's gate

/// H3 (lane-replica containment): a lane path the replica will not reach. Either it names something no lane path may
/// (an empty, `.`, `..` or `.git` component in any letter case, a NUL, a leading `/`), or one of its directory
/// components is a symbolic link on this disk now. An op meeting one is never applied: it is held as pending reconcile
/// and consumed (`LaneReplica.refusal(of:)`).
private struct LaneTreeRefusal: Error, CustomStringConvertible {
    /// What kind of refusal (h3-sdk-fix-4-p1: a NAME refusal of an entry the replica already holds drops that entry,
    /// review 2 S3-A; the others hold the op).
    enum Kind { case name, link, reserved, target, collision }

    var path: String
    var reason: String
    var kind: Kind

    /// h3-sdk-fix-4-p1 (S3-F): the path is a peer's or an agent's text; logged escaped and bounded.
    var description: String { "\(HydrangeaPathBytes.printable(path)): \(reason)" }

    static func name(_ path: String) -> LaneTreeRefusal {
        LaneTreeRefusal(
            path: path,
            reason: "the path has a component no lane path may have (empty, ., .., a NUL, or .git in any spelling a "
                + "disk may fold to it: any letter case, ignored code points, trailing dots or spaces, a : stream, git~1)",
            kind: .name)
    }

    static func link(_ path: String, at component: String) -> LaneTreeRefusal {
        LaneTreeRefusal(
            path: path,
            reason: "its directory component \(HydrangeaPathBytes.printable(component)) is a symbolic link in this "
                + "tree; never followed",
            kind: .link)
    }

    /// H3 (h3-lane-fix-1, S1-2): a root lane's path below `.nucleic` (or the configured base of the other lanes),
    /// where this device keeps the lanes, the worktrees and the trunk of the project: never lane content.
    /// h3-sdk-fix-4-p1 (S1-B): compared under the follower's folding; `.nucleic` at any depth of a root lane.
    static func reserved(_ path: String, prefix: [String]) -> LaneTreeRefusal {
        LaneTreeRefusal(
            path: path,
            reason: "the path is under \(HydrangeaPathBytes.printable(prefix.joined(separator: "/"))), which this "
                + "device keeps for its own worktrees and lanes, in a spelling this disk may take for it; a root lane "
                + "never writes there",
            kind: .reserved)
    }

    /// h3-sdk-fix-4-p1 (S1-B): a root lane's op that would make a proper ancestor of a reserved folder a file or a link
    /// (or move it, or move something onto it): the ancestor may only be a directory the lane uses.
    static func reservedAncestor(_ path: String, prefix: [String]) -> LaneTreeRefusal {
        LaneTreeRefusal(
            path: path,
            reason: "the path is a folder above \(HydrangeaPathBytes.printable(prefix.joined(separator: "/"))), which "
                + "this device keeps for its own worktrees and lanes; a root lane may use it as a directory, never "
                + "replace or move it",
            kind: .reserved)
    }

    /// Review S5-4: a link whose text holds a NUL, which `symlinkat` would cut short.
    static func target(_ path: String) -> LaneTreeRefusal {
        LaneTreeRefusal(path: path, reason: "the link's text holds a NUL", kind: .target)
    }

    /// h3-sdk-fix-4-p1 (review 2, S2-A): the lane already holds a path that is the same characters in other bytes (a
    /// precomposed and a decomposed spelling): `LaneReplicaState.entries`, keyed by `String`, would merge the two,
    /// while the disk (ext4, git) keeps two names. h3-sdk-fix-6-r1 (review sdk-3, F-7): or the same name in another
    /// letter case (`HydrangeaPathBytes.foldKey`), which a folding disk takes for one entry.
    static func collision(_ path: String, with held: String) -> LaneTreeRefusal {
        LaneTreeRefusal(
            path: path,
            reason: "the lane already holds \(HydrangeaPathBytes.printable(held)), the same characters in other bytes "
                + "or the same name in another letter case (one entry on a disk that folds names); two such names are "
                + "never merged",
            kind: .collision)
    }
}

/// H3 (h3-lane-fix-1, review S1-2): the lane's own folder is reached through a symbolic link below its anchor (the
/// follower's checkout, the configured base of its lanes, or the node's directory). The whole lane is refused: every
/// apply blocks (D6) with this as its reason and is retried with the next frame, never in a loop, so the lane resumes
/// once the link is gone. Nothing is followed meanwhile. h3-sdk-fix-4-p1 (review 2, S2-D): also a lane folder that is
/// not below its anchor at all (by spelling, nor by the identity of the folders): never opened by its own path.
private struct LaneRootRefusal: Error, CustomStringConvertible {
    var description: String

    /// The link, relative to the anchor.
    static func link(_ folder: String) -> LaneRootRefusal {
        LaneRootRefusal(
            description: "the lane's folder is reached through a link: \(HydrangeaPathBytes.printable(folder))")
    }

    static func unanchored(_ text: String) -> LaneRootRefusal {
        LaneRootRefusal(description: text)
    }
}

/// H3 (lane-replica containment): the ONE way `LaneReplica` reaches an object of its tree for a path an op, a listing,
/// its entries or its journal name. Every component is validated (`components`). The object is reached by a descriptor
/// walk from a descriptor of the root: each directory component is opened `O_DIRECTORY | O_NOFOLLOW` relative to the
/// last one (made with `mkdirat` first when the call creates and it is missing), so a link at ANY directory component
/// fails the call with a `LaneTreeRefusal`. The final call is made relative to the parent's descriptor: `fstatat` and
/// `readlinkat` with no follow, `openat` with `O_NOFOLLOW`, `unlinkat`, `renameat` between two parents' descriptors,
/// `symlinkat`, `mkdirat`. A link is only ever made, renamed over, read as its own text or unlinked: nothing here
/// resolves one, whatever its target (a link leaving the tree is legitimate content). The tests' fault seam (any
/// `LaneFileSystem` but the live one): the directory components are checked by `lstat` through the seam (made with
/// its `createDirectory` when missing), and the final call is the seam's by path, as before. Only POSIX.1-2008 calls
/// that Darwin and Glibc both export (`openat`, `fstatat`, `readlinkat`, `mkdirat`, `symlinkat`, `renameat`,
/// `unlinkat`, `fdopendir`, `readdir`, `dup`, `fstat`); nothing is platform-guarded but `st_flags`/`st_mtimespec`, as
/// in `LiveLaneFileSystem.lstat`. Review S5-3: this module is Darwin and Glibc only (as `posixRename` already is); no
/// Musl or Windows spelling is offered.
///
/// H3 (h3-lane-fix-1, review S1-2): the walk does not start at the root's own path. It starts at an ANCHOR, opened by
/// its path (the user's own configuration: links above it are accepted), and opens every component from there down to
/// the root `O_DIRECTORY | O_NOFOLLOW` too, on EVERY call: no descriptor is kept between calls, so a root the node
/// removes and re-creates at the same path is simply found again, and a link planted below the anchor at any time is
/// met by the next call. A link there is a `LaneRootRefusal` (the whole lane blocks); a link below the root is a
/// `LaneTreeRefusal` (that op is held). A root lane's reserved prefixes (`.nucleic`, the base of the other lanes)
/// are refused by name, with the same folding as `.git`.
private struct LaneTreeGate: Sendable {
    let root: String
    /// Where the walk starts (opened by path), and the components from it down to `root`.
    let anchor: String
    let walk: [String]
    /// h3-sdk-fix-4-p1 (review 2, S2-D): set when `root` is not below the anchor it was given (`rootWalk`): every call
    /// is then a `LaneRootRefusal` with this text, and nothing is opened.
    let unanchored: String?
    /// Relative prefixes of the tree no path may name (`LaneTreeRefusal.reserved`).
    let reserved: [[String]]
    /// h3-sdk-fix-4-p1 (S1-B): a root lane refuses a component spelling `.nucleic` at ANY depth (a nested project's
    /// own `.nucleic/worktrees/.lanes/<id>` holds lane folders too).
    let nucleicAnyDepth: Bool
    let base: any LaneFileSystem
    /// The live file system: descriptors. Any other: the seam, by path.
    let live: Bool
    /// The most levels `resolvesWithin` climbs (h3-sdk-fix-8: the removal walk no longer has a depth bound; it is bounded
    /// in descriptors, `maxHeldRemovalLevels`).
    static let maxRemovalDepth = 256

    /// A gate whose root is its own anchor (`park`'s stamp directory, which the node makes under its own state).
    init(root: URL, base: any LaneFileSystem) {
        self.init(root: root, anchor: root.path, walk: [], reserved: [], base: base)
    }

    init(
        root: URL, anchor: String, walk: [String], reserved: [[String]], base: any LaneFileSystem,
        unanchored: String? = nil, nucleicAnyDepth: Bool = false
    ) {
        self.root = root.path
        self.anchor = anchor
        self.walk = walk
        self.unanchored = unanchored
        self.reserved = reserved
        self.nucleicAnyDepth = nucleicAnyDepth
        self.base = base
        live = base is LiveLaneFileSystem
    }

    /// How a root is reached: the anchor to open, the components from it down to the root, and the refusal text when
    /// the root is not below the anchor.
    struct RootWalk {
        var anchor: String
        var components: [String]
        var unanchored: String?
    }

    /// The anchor to open and the components from it down to `root` (`relation`). No anchor: the root is its own.
    /// h3-sdk-fix-4-p1 (review 2, S2-D): a root that is not below its anchor is no longer opened by its own path
    /// (a silent fall-back that opened `.nucleic` and `worktrees` by path for a spelling mismatch): it is refused.
    /// h3-sdk-fix-5-q1 (review sdk-2, B-1): the identity search of `relation` is bounded by the root's lexical base
    /// (`laneBase`), so nothing at or below the lane's own components is resolved: a root that is only "below" its
    /// anchor through a link there is refused (`unanchored`), the blocked-apply channel.
    static func rootWalk(from anchor: URL?, to root: URL) -> RootWalk {
        guard let anchor else { return RootWalk(anchor: root.path, components: [], unanchored: nil) }
        let start = anchor.path
        if let below = relation(of: root.path, to: start, identityWithin: laneBase(of: root.path)) {
            return RootWalk(anchor: start, components: below, unanchored: nil)
        }
        // h3-sdk-fix-6-r1 (review sdk-3, F-8): the root IS the anchor, through the user's own link (`isUsersSpelling`):
        // the anchor itself, nothing below it to walk.
        if isUsersSpelling(of: start, root: root.path) {
            return RootWalk(anchor: start, components: [], unanchored: nil)
        }
        return RootWalk(
            anchor: start, components: [],
            unanchored: "the lane's folder \(HydrangeaPathBytes.printable(root.path)) is not below its anchor "
                + "\(HydrangeaPathBytes.printable(start)) (by spelling nor by the folders themselves); never opened by "
                + "its own path")
    }

    /// h3-sdk-fix-4-p1 (review 2, S2-D; S1-B): the components from `anchor` down to `path` (empty when they are one
    /// folder), or nil when `path` is not below `anchor`. First by spelling: both made lexical on bytes
    /// (`HydrangeaPathBytes.lexical`), `path`'s bytes `anchor`'s followed by 0x2F. Else by identity: the anchor's
    /// `(st_dev, st_ino)` (`stat`, links followed: the anchor is the user's own configuration) against each prefix of
    /// `limit` from the TOP down, the first match ending the search (a spelling through `/private`, another case or
    /// normal form on APFS, a symlinked project folder). Both must be absolute.
    ///
    /// h3-sdk-fix-5-q1 (review sdk-2, B-1): `limit` is the path as CONFIGURED (lexical bytes), above everything a lane
    /// or an agent may make: for a lane folder its base (`laneBase`: `<base>` of `<base>/.lanes/<id>` or of
    /// `<base>/<slug>`), for a configured base the base itself. Only its prefixes are ever resolved; `path`'s rest below
    /// `limit` is appended lexically and walked without following by the caller. The search used to run over every
    /// prefix of `path`, so a link AT `<base>/.lanes/<id>` pointing at the checkout made the checkout the anchor with an
    /// empty walk, and the session lane's ops were written into the checkout. `path` not lexically at or below `limit`,
    /// or no `limit`: no identity search (nil unless the spelling shows it).
    static func relation(of path: String, to anchor: String, identityWithin limit: String?) -> [String]? {
        guard let target = HydrangeaPathBytes.lexical(path), let start = HydrangeaPathBytes.lexical(anchor),
            target.utf8.first == HydrangeaPathBytes.slash, start.utf8.first == HydrangeaPathBytes.slash
        else { return nil }
        if let below = HydrangeaPathBytes.relative(target, below: start) {
            return HydrangeaPathBytes.nonEmptyComponents(below)
        }
        guard let limit, let bound = HydrangeaPathBytes.lexical(limit), bound.utf8.first == HydrangeaPathBytes.slash,
            let rest = HydrangeaPathBytes.relative(target, below: bound)
        else { return nil }
        var anchorInfo = stat()
        guard stat(start, &anchorInfo) == 0 else { return nil }
        let parts = HydrangeaPathBytes.nonEmptyComponents(bound)
        let tail = HydrangeaPathBytes.nonEmptyComponents(rest)
        var prefix = ""
        for (index, part) in parts.enumerated() {
            prefix += "/" + part
            var info = stat()
            guard stat(prefix, &info) == 0 else { return nil }
            if info.st_dev == anchorInfo.st_dev, info.st_ino == anchorInfo.st_ino {
                return Array(parts[(index + 1)...]) + tail
            }
        }
        return nil
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-8): whether `root` is the folder `anchor` itself, named through a link the USER
    /// made (`~/proj -> ~/code/proj` as a lease's tree, the checkout `~/code/proj`): then `anchor` is the root's anchor
    /// and nothing lies below it to walk. Since h3-sdk-fix-5-q1 such a tree matched nothing (its identity search stops
    /// at its lexical parent, `laneBase`) and was refused at the link.
    ///
    /// All of these, else false:
    /// 1. `root` is not a lane in a lanes folder: its lexical parent is its `laneBase` (not `<base>/.lanes`);
    /// 2. `root` and `anchor`, resolved (`stat`, links followed: both name configured places), are ONE folder
    ///    (`st_dev`, `st_ino`);
    /// 3. the folder that holds `root`'s last name, as the kernel finds it (its lexical parent opened by path, links
    ///    followed), is neither `anchor` nor below it, nor any of `others` (the node's directory) nor below one,
    ///    judged by identity from that folder up through `..` to the top (`resolvesWithin`; any failure counts as
    ///    below).
    ///
    /// How this is told from the hole h3-sdk-fix-5-q1 closed (a link at `<base>/.lanes/<id>`, at `<base>/.lanes`, at a
    /// staged `<base>/<slug>`, pointing at the checkout or the node's directory): by WHO can write the folder that
    /// holds the link. An agent writes inside the checkout (the root checkout's agent: `<checkout>/.nucleic/...`,
    /// whatever spelling reaches it) and inside its own worktree, never the folder holding that worktree; a peer writes
    /// only lane content inside lane trees, through the gate; the node writes its own directory and the lanes folders.
    /// Rule 1 refuses every lane in a `.lanes` folder (where the node keeps them; the hole's first two forms); rule 3
    /// refuses every link standing in a folder that physically lies in the checkout or the node's directory (the
    /// third form with a base inside the checkout, and any spelling that reaches such a folder through the user's own
    /// aliases, since the folder is judged where the kernel finds it, not by its spelling). What is left is a link in
    /// a folder only the user (or a staged lane's base outside the checkout, which only the node and the user write)
    /// can write: the user's own spelling of the checkout.
    static func isUsersSpelling(of anchor: String, root: String, outside others: [String] = []) -> Bool {
        guard let tree = HydrangeaPathBytes.lexical(root), tree.utf8.first == HydrangeaPathBytes.slash,
            let parent = HydrangeaPathBytes.parent(tree), HydrangeaPathBytes.same(laneBase(of: tree), parent)
        else { return false }
        var treeInfo = stat()
        var anchorInfo = stat()
        guard stat(tree, &treeInfo) == 0, stat(anchor, &anchorInfo) == 0,
            treeInfo.st_dev == anchorInfo.st_dev, treeInfo.st_ino == anchorInfo.st_ino
        else { return false }
        return !resolvesWithin(parent, [anchor] + others)
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-8): whether the folder `path` resolves to (opened by path, links followed: a
    /// configured location) is one of `folders` (each resolved likewise) or lies below one, by identity: its own
    /// `(st_dev, st_ino)`, then each `..` above it (`openat(fd, "..")`, which the kernel resolves physically, mount
    /// points included) up to the top, where `..` is the folder itself. True also when anything cannot be opened or
    /// looked at, or after `maxRemovalDepth` levels (fail closed: a caller refuses on true). Every descriptor closed.
    static func resolvesWithin(_ path: String, _ folders: [String]) -> Bool {
        var identities: [(device: dev_t, inode: ino_t)] = []
        for folder in folders {
            var info = stat()
            if stat(folder, &info) == 0 { identities.append((device: info.st_dev, inode: info.st_ino)) }
        }
        var current = openat(AT_FDCWD, path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { return true }
        var within = true
        for _ in 0..<maxRemovalDepth {
            var info = stat()
            guard fstat(current, &info) == 0 else { break }
            if identities.contains(where: { $0.device == info.st_dev && $0.inode == info.st_ino }) { break }
            let up = openat(current, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard up >= 0 else { break }
            var upInfo = stat()
            let looked = fstat(up, &upInfo) == 0
            _ = close(current)
            current = up
            guard looked else { break }
            if upInfo.st_dev == info.st_dev, upInfo.st_ino == info.st_ino {
                within = false
                break
            }
        }
        _ = close(current)
        return within
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-1): the configured base a lane folder at `root` belongs to, as its path shows
    /// it (lexical bytes, no link resolved): `<base>` for `<base>/.lanes/<id>`, the parent for `<base>/<slug>` and for
    /// any other folder (`<node>/lanes/<dir>` for `<node>/lanes/<dir>/tree`). What lies below it (`.lanes/<id>`,
    /// `<slug>`, `tree`) is the lane's own: never resolved by `relation`.
    static func laneBase(of root: String) -> String {
        let path = HydrangeaPathBytes.lexical(root) ?? root
        let parent = HydrangeaPathBytes.parent(path) ?? "/"
        return HydrangeaPathBytes.same(HydrangeaPathBytes.lastComponent(parent), HydrangeaLanePlacement.directory)
            ? (HydrangeaPathBytes.parent(parent) ?? "/") : parent
    }

    /// The components of a lane path; nil for a name no lane path may have. H3 (h3-lane-fix-1, S1-1): `.git` in any
    /// spelling a folding disk takes for it (`HydrangeaProtectedNames.isGitDirectory`, git's `verify_path` rule).
    /// h3-lane-fix-1: cut at `/` BYTES (`HydrangeaProtectedNames.components`), as the kernel cuts it. The first gate
    /// cut by `Character`, so `l/\u{301}x` (a `/` merged with a combining mark) was ONE component, and the final
    /// `openat(parent, "l/\u{301}x", O_NOFOLLOW)` let the kernel walk `l`, following it when it is a link.
    static func components(_ path: String) -> [String]? {
        guard !path.isEmpty, path.utf8.first != UInt8(ascii: "/"), !path.utf8.contains(0) else { return nil }
        let parts = HydrangeaProtectedNames.components(path)
        guard !parts.contains(where: {
            $0.isEmpty || $0 == "." || $0 == ".." || HydrangeaProtectedNames.isGitDirectory($0)
        })
        else { return nil }
        return parts
    }

    func fullPath(_ path: String) -> String { root + "/" + path }

    /// The lane path a full path below the root names; nil for any other path.
    func relative(_ full: String) -> String? {
        // h3-lane-fix-1: compared as bytes. `hasPrefix` compares `Character`s, so a lane path starting with a combining
        // mark (`<root>/\u{301}d/x`, its `/` merged with the mark) was "not below the root", and `LaneGatedFileSystem`
        // sent it to the file system by path, following links.
        let prefix = Array((root + "/").utf8)
        guard full.utf8.starts(with: prefix) else { return nil }
        return String(decoding: full.utf8.dropFirst(prefix.count), as: UTF8.self)
    }

    /// This gate as a `LaneFileSystem` for `LaneBackup`'s reads of the tree (h3-sdk-fix-4-p1: nothing outside the tree).
    var files: LaneGatedFileSystem { LaneGatedFileSystem(gate: self) }

    /// `files`, also reaching `backupRoot` (by path, through the replica's own file system), and nothing else.
    func backupFiles(backupRoot: URL) -> LaneGatedFileSystem {
        LaneGatedFileSystem(gate: self, outsideRoot: backupRoot.path)
    }

    private func validated(_ path: String) throws -> [String] {
        guard let parts = Self.components(path) else { throw LaneTreeRefusal.name(path) }
        // H3 (h3-lane-fix-1, S1-2): a root lane never names `.nucleic` (nor the configured base of the other lanes),
        // in any spelling a folding disk takes for it.
        // h3-sdk-fix-4-p1 (S1-B): under the follower's folding (`spellsReserved`: the Kelvin sign, the long s, other
        // letter cases and normal forms included).
        if let prefix = reserved.first(where: { HydrangeaProtectedNames.hasPrefix(path, $0) }) {
            throw LaneTreeRefusal.reserved(path, prefix: prefix)
        }
        if nucleicAnyDepth,
            parts.contains(where: {
                HydrangeaProtectedNames.spellsReserved($0, HydrangeaProtectedNames.nucleicDirectory)
            })
        {
            throw LaneTreeRefusal.reserved(path, prefix: ["…", HydrangeaProtectedNames.nucleicDirectory])
        }
        return parts
    }

    /// h3-sdk-fix-4-p1 (S1-B): the refusal of an op that would make `path` a file or a link, or move it or move
    /// something onto it, when `path` is a PROPER ancestor of a reserved prefix (`wt` for `wt/repo`). Creating it as a
    /// directory on the way to another path, or using it as one, stays allowed. Names only: no disk is looked at.
    func reservedAncestor(_ path: String) -> LaneTreeRefusal? {
        reserved.first(where: { HydrangeaProtectedNames.isProperAncestor(path, of: $0) })
            .map { LaneTreeRefusal.reservedAncestor(path, prefix: $0) }
    }

    private func parentPath(_ parts: [String]) -> String {
        parts.count == 1 ? root : fullPath(parts.dropLast().joined(separator: "/"))
    }

    /// The refusal `path` meets on the disk as it is now, changing nothing; nil when none. A missing component, or one
    /// that is a file, is not a refusal: the call itself fails on it with its errno, as before.
    func refusal(_ path: String) -> LaneTreeRefusal? {
        do {
            let parts = try validated(path)
            if live {
                let parent = try openParent(parts, path: path, creating: false)
                _ = close(parent)
            } else {
                try checkParents(parts, path: path, creating: false)
            }
            return nil
        } catch let refusal as LaneTreeRefusal {
            return refusal
        } catch {
            return nil
        }
    }

    // MARK: The walk

    /// H3 (h3-lane-fix-1): the link below the anchor on the way to the root, as a refusal of the whole lane; nil when
    /// there is none (a missing or unopenable component is not one: the call itself fails on it, as before).
    func rootRefusal() -> LaneRootRefusal? {
        if let unanchored { return LaneRootRefusal.unanchored(unanchored) }
        guard !walk.isEmpty else { return nil }
        do {
            if live {
                let directory = try openRoot(creating: false)
                _ = close(directory)
            } else {
                try checkRoot(creating: false)
            }
            return nil
        } catch let refusal as LaneRootRefusal {
            return refusal
        } catch {
            return nil
        }
    }

    /// Makes the root: the anchor by its path when it is missing (the user's configured location, as
    /// `createDirectory(withIntermediateDirectories:)` made it before), then each component below it with `mkdirat`
    /// in the descriptor of the last, never through a link. Throws `LaneRootRefusal` for a link on the way.
    func createRoot() throws {
        if let unanchored { throw LaneRootRefusal.unanchored(unanchored) }
        guard live else {
            try checkRoot(creating: true)
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
            return
        }
        let directory = try openRoot(creating: true)
        _ = close(directory)
    }

    /// A descriptor of the root: the anchor opened by its path (`O_DIRECTORY`; links above and at it are the user's
    /// configuration), then every component down to the root `O_DIRECTORY | O_NOFOLLOW` relative to the last (with
    /// `creating`, a missing one made with `mkdirat` first). A link there is a `LaneRootRefusal`; any other failure
    /// throws its errno. Every descriptor but the one returned is closed on every path.
    private func openRoot(creating: Bool) throws -> Int32 {
        try openWalk(walk[...], creating: creating)
    }

    /// `openRoot` down to `parts` (a prefix of `walk`). With `creating`, a missing anchor is made first, by its own
    /// bytes (review 2, S5-7: `FileManager` decomposes a path on Darwin, which the `openat` that follows does not).
    private func openWalk(_ parts: ArraySlice<String>, creating: Bool) throws -> Int32 {
        if let unanchored { throw LaneRootRefusal.unanchored(unanchored) }
        var directory = openat(AT_FDCWD, anchor, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if directory < 0, errno == ENOENT, creating {
            Self.makeDirectories(anchor)
            directory = openat(AT_FDCWD, anchor, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        guard directory >= 0 else {
            throw LaneFileError(code: errno, operation: "open", path: walk.isEmpty ? root : anchor)
        }
        var walked = ""
        for part in parts {
            walked += walked.isEmpty ? part : "/" + part
            var next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, creating {
                if mkdirat(directory, part, 0o777) == 0 || errno == EEXIST {
                    next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
            }
            guard next >= 0 else {
                let code = errno
                let linked = Self.isLink(directory, part)
                _ = close(directory)
                if linked { throw LaneRootRefusal.link(walked) }
                throw LaneFileError(code: code == ELOOP ? ENOTDIR : code, operation: "open", path: root)
            }
            _ = close(directory)
            directory = next
        }
        return directory
    }

    /// `mkdir -p` of an absolute path by its own bytes (`mkdir(2)` per lexical prefix, `EEXIST` taken as made): the
    /// node's or the user's configured location of an anchor, links above it followed as before.
    static func makeDirectories(_ path: String) {
        guard let lexical = HydrangeaPathBytes.lexical(path), lexical.utf8.first == HydrangeaPathBytes.slash else {
            return
        }
        var prefix = ""
        for part in HydrangeaPathBytes.nonEmptyComponents(lexical) {
            prefix += "/" + part
            _ = mkdir(prefix, 0o777)
        }
    }

    // MARK: The lane's folder itself (h3-sdk-fix-4-p1, review 2 S1-A)

    /// A descriptor of the directory that holds the root, and the root's name in it: the walk without its last
    /// component (no link followed), or, for a root that is its own anchor, its parent opened by path (the node's own
    /// choice of path). With `creating`, missing folders on the way are made as `openWalk` makes them.
    private func openRootParent(creating: Bool) throws -> (fd: Int32, name: String) {
        if let unanchored { throw LaneRootRefusal.unanchored(unanchored) }
        if let last = walk.last {
            return (try openWalk(walk.dropLast(), creating: creating), last)
        }
        guard let lexical = HydrangeaPathBytes.lexical(root), let parent = HydrangeaPathBytes.parent(lexical) else {
            throw LaneFileError(code: EINVAL, operation: "open", path: root)
        }
        let name = HydrangeaPathBytes.lastComponent(lexical)
        guard HydrangeaPathBytes.isComponent(name) else { throw LaneFileError(code: EINVAL, operation: "open", path: root) }
        if creating { Self.makeDirectories(parent) }
        let fd = openat(AT_FDCWD, parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw LaneFileError(code: errno, operation: "open", path: parent) }
        return (fd, name)
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-2): `(st_dev, st_ino)` of the root as the walk opens it (`openRoot`: no link
    /// followed below the anchor); nil when it cannot be opened so, or on the tests' seam (nothing to compare there).
    func rootIdentity() -> (device: UInt64, inode: UInt64)? {
        guard live, unanchored == nil, let directory = try? openRoot(creating: false) else { return nil }
        defer { _ = close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0 else { return nil }
        return (UInt64(truncatingIfNeeded: info.st_dev), UInt64(truncatingIfNeeded: info.st_ino))
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-6): a descriptor of the root by the walk (`openRoot`: the anchor by its path,
    /// every component below it `O_DIRECTORY | O_NOFOLLOW`), handed to the caller to hold (`LaneHeldTree`, which closes
    /// it); nil when the root is not reached so, or on the tests' seam.
    func openHeldRoot() -> Int32? {
        guard live, unanchored == nil, let directory = try? openRoot(creating: false) else { return nil }
        return directory
    }

    /// h3-sdk-int-4 (assigned correction one): whether the root's volume folds letter case, asked through the root's
    /// own descriptor as the walk opens it (`openHeldRoot`); true (folds, the safe answer for the key guard) when the
    /// root is not reached so.
    func rootFoldsLetterCase() -> Bool {
        guard let directory = openHeldRoot() else { return true }
        defer { _ = close(directory) }
        return Self.foldsLetterCase(directory)
    }

    /// Darwin: `fpathconf(_PC_CASE_SENSITIVE)` (1: case-sensitive; 0, or an error: folds). Linux (h3-sdk-fix-7, item 1,
    /// H3-D151): folds UNLESS the volume's `statfs` type is a known case-sensitive one (`LaneVolumeCase`:
    /// `LaneVolumeCase.fileSystemType`, then `LaneVolumeCase.linuxFolds`), and then only the per-directory case-folding
    /// inode flag (`FS_CASEFOLD_FL` 0x40000000, read with `FS_IOC_GETFLAGS`) makes it fold. An unknown type (FUSE and
    /// virtiofs, 9p, NFS, SMB/CIFS, vfat, exfat, ntfs3, ZFS, bcachefs, …), a failing or missing `fstatfs`, and an
    /// architecture other than x86_64 and arm64 read "folds" (the key guard holds names that differ only in case: the
    /// honest loss where such a volume keeps them apart). Residuals: the answer is per lane root (a different file
    /// system mounted below it is not seen, on either platform), a flag on a subdirectory alone is not seen, and an XFS
    /// made with ASCII-only folding counts as case-sensitive. Neither flag constant is in the Glibc module's headers
    /// (`FS_IOC_GETFLAGS` is a function-like macro, `_IOR('f', 1, long)`), so both are spelled here from the kernel's
    /// `include/uapi/linux/fs.h` (`FS_IOC_GETFLAGS`, `FS_CASEFOLD_FL`) for the generic ioctl encoding of x86_64 and arm64
    /// (0x80086601); elsewhere on Linux the flag reads absent, and so does an ioctl error (a file system without inode
    /// flags). The kernel writes an `int` through the pointer: the 8-byte buffer starts at 0 (little-endian on both
    /// architectures, so the flag lands in the low bytes). Any other platform: folds. The flag is read for every volume
    /// (one ioctl, which fails where the type keeps no inode flags) and only consulted for a known type.
    /// h3-sdk-fix-9 (review sdk-5, S8-5): the same rule on a fully static musl build (the shipped Linux daemon): the
    /// type is read by `fstatfs` called directly there (`LaneVolumeCase.fileSystemType`), since such a binary has no
    /// dynamic loader to look the call up with; the ioctl is the Swift overlay's (`ioctl(_:_: UInt, _:)`), present for
    /// Glibc and Musl alike.
    static func foldsLetterCase(_ descriptor: Int32) -> Bool {
        #if canImport(Darwin)
        return fpathconf(descriptor, _PC_CASE_SENSITIVE) != 1
        #elseif canImport(Glibc) || canImport(Musl)
        let flagged: Bool
        #if arch(x86_64) || arch(arm64)
        let getFlags: UInt = 0x8008_6601
        let caseFoldFlag = 0x4000_0000
        var flags = 0
        let got = withUnsafeMutablePointer(to: &flags) { ioctl(descriptor, getFlags, UnsafeMutableRawPointer($0)) }
        flagged = got == 0 && flags & caseFoldFlag != 0
        #else
        flagged = false
        #endif
        return LaneVolumeCase.linuxFolds(
            fileSystemType: LaneVolumeCase.fileSystemType(descriptor), caseFoldFlag: flagged)
        #else
        return true
        #endif
    }

    /// What stands at the root itself (`fstatat` with no follow in its parent's descriptor); nil when nothing does.
    func rootKind() throws -> LaneFileStatus.Kind? {
        let parent = try openRootParent(creating: false)
        defer { _ = close(parent.fd) }
        var info = stat()
        guard fstatat(parent.fd, parent.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw LaneFileError(code: errno, operation: "lstat", path: root)
        }
        return Self.statusOf(info).kind
    }

    /// Removes the root and everything below it through descriptors (`removeEntry`: a link unlinked as itself, never
    /// followed; nothing on another volume entered). Nothing there is not a failure. A link ON the way to the root is
    /// a `LaneRootRefusal` and nothing is removed.
    func removeRoot() throws {
        let parent = try openRootParent(creating: false)
        defer { _ = close(parent.fd) }
        var parentInfo = stat()
        guard fstat(parent.fd, &parentInfo) == 0 else {
            throw LaneFileError(code: errno, operation: "remove", path: root)
        }
        let code = Self.removeEntry(
            parent.fd, Array(parent.name.utf8CString), device: parentInfo.st_dev, depth: 0)
        guard code == 0 || code == ENOENT else { throw LaneFileError(code: code, operation: "remove", path: root) }
    }

    /// Moves the root to `destination`'s root by one `renameat` between the two parents' descriptors (the
    /// destination's missing folders made with `mkdirat` on its walk). `EEXIST` when something stands at the
    /// destination already; `EXDEV` across volumes (the caller decides). Neither walk follows a link.
    func moveRoot(to destination: LaneTreeGate) throws {
        let target = try destination.openRootParent(creating: true)
        defer { _ = close(target.fd) }
        var info = stat()
        if fstatat(target.fd, target.name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            throw LaneFileError(code: EEXIST, operation: "rename", path: destination.root)
        }
        let source = try openRootParent(creating: false)
        defer { _ = close(source.fd) }
        guard renameat(source.fd, source.name, target.fd, target.name) == 0 else {
            throw LaneFileError(code: errno, operation: "rename", path: root)
        }
    }

    /// What stands at `name` directly in the root (one component, any name: `.git` included, which `validated` would
    /// refuse as a lane path); nil when nothing does.
    func entryKind(_ name: String) throws -> LaneFileStatus.Kind? {
        guard HydrangeaPathBytes.isComponent(name) else { throw LaneFileError(code: EINVAL, operation: "lstat", path: root) }
        let directory = try openRoot(creating: false)
        defer { _ = close(directory) }
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw LaneFileError(code: errno, operation: "lstat", path: root + "/" + name)
        }
        return Self.statusOf(info).kind
    }

    /// The bytes of the regular file `name` directly in the root, at most `limit` (more: nil); nil when it is not a
    /// regular file (a link is never opened) or cannot be read.
    func readEntry(_ name: String, limit: Int) -> Data? {
        guard HydrangeaPathBytes.isComponent(name), let directory = try? openRoot(creating: false) else { return nil }
        defer { _ = close(directory) }
        let fd = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG),
            info.st_size >= 0, Int(info.st_size) <= limit
        else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count <= limit {
            let count = read(fd, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
        }
        return nil
    }

    /// Removes `name` directly in the root, whatever it is (`removeEntry`: a directory emptied through its own
    /// descriptor, a link or a file unlinked as itself, nothing on another volume entered). Nothing there is fine.
    func removeChild(_ name: String) throws {
        guard HydrangeaPathBytes.isComponent(name) else { throw LaneFileError(code: EINVAL, operation: "remove", path: root) }
        let directory = try openRoot(creating: false)
        defer { _ = close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0 else { throw LaneFileError(code: errno, operation: "remove", path: root) }
        let code = Self.removeEntry(directory, Array(name.utf8CString), device: info.st_dev, depth: 0)
        guard code == 0 || code == ENOENT else {
            throw LaneFileError(code: code, operation: "remove", path: root + "/" + name)
        }
    }

    /// `renameat` of `sourceName` in `source`'s root onto `name` in this root (both walked without following a link;
    /// a file or a link at `name` is replaced as an object).
    func moveEntry(_ name: String, from source: LaneTreeGate, named sourceName: String) throws {
        guard HydrangeaPathBytes.isComponent(name), HydrangeaPathBytes.isComponent(sourceName) else {
            throw LaneFileError(code: EINVAL, operation: "rename", path: root)
        }
        let directory = try openRoot(creating: false)
        defer { _ = close(directory) }
        let from = try source.openRoot(creating: false)
        defer { _ = close(from) }
        guard renameat(from, sourceName, directory, name) == 0 else {
            throw LaneFileError(code: errno, operation: "rename", path: root + "/" + name)
        }
    }

    /// The names directly in the root, as BYTES (`readdir`; `.` and `..` left out): a name that is not UTF-8 stays
    /// what it is.
    func entryNames() throws -> [[UInt8]] {
        let directory = try openRoot(creating: false)
        defer { _ = close(directory) }
        let listing = dup(directory)
        guard listing >= 0 else { throw LaneFileError(code: errno, operation: "list", path: root) }
        guard let stream = fdopendir(listing) else {
            let code = errno
            _ = close(listing)
            throw LaneFileError(code: code, operation: "list", path: root)
        }
        defer { _ = closedir(stream) }
        var names: [[UInt8]] = []
        while let entry = readdir(stream) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw in Array(raw.prefix(while: { $0 != 0 })) }
            if name == [0x2E] || name == [0x2E, 0x2E] { continue }
            names.append(name)
        }
        return names
    }

    /// Removes the entry named by `bytes` directly in the root (`removeEntry`), whatever the name's encoding.
    func removeChild(bytes name: [UInt8]) throws {
        guard HydrangeaPathBytes.isComponent(name) else { throw LaneFileError(code: EINVAL, operation: "remove", path: root) }
        let directory = try openRoot(creating: false)
        defer { _ = close(directory) }
        var info = stat()
        guard fstat(directory, &info) == 0 else { throw LaneFileError(code: errno, operation: "remove", path: root) }
        let code = Self.removeEntry(directory, name.map { CChar(bitPattern: $0) } + [0], device: info.st_dev, depth: 0)
        guard code == 0 || code == ENOENT else { throw LaneFileError(code: code, operation: "remove", path: root) }
    }

    /// The seam's form of `openRoot`: every component from the anchor down to the root a directory by `lstat` through
    /// the seam (made through the seam when missing and `creating`). A link is a `LaneRootRefusal`; a missing one
    /// ends the check (the call fails on it, as before).
    private func checkRoot(creating: Bool) throws {
        if let unanchored { throw LaneRootRefusal.unanchored(unanchored) }
        var walked = ""
        for part in walk {
            walked += walked.isEmpty ? part : "/" + part
            let prefix = anchor.utf8.last == HydrangeaPathBytes.slash ? anchor + walked : anchor + "/" + walked
            let status: LaneFileStatus
            do {
                status = try base.lstat(prefix)
            } catch let failure as LaneFileError where failure.code == ENOENT {
                guard creating else { return }
                do {
                    try base.createDirectory(prefix)
                } catch let raced as LaneFileError where raced.code == EEXIST {
                    // Made meanwhile: looked at below like any other.
                }
                status = try base.lstat(prefix)
            }
            switch status.kind {
            case .directory: continue
            case .symlink: throw LaneRootRefusal.link(walked)
            case .regular, .other: throw LaneFileError(code: ENOTDIR, operation: "open", path: root)
            }
        }
    }

    /// A descriptor of the directory holding `parts`' last component: the root (`openRoot`), then one component at a
    /// time, `O_DIRECTORY | O_NOFOLLOW` relative to the last; with `creating`, a missing one is made with `mkdirat`
    /// (mode 0777 less the umask, as `FileManager` makes them) and opened the same way. A link at any component is a
    /// refusal. Anything else that fails throws its errno. Review S5-1: the errno for a link at a directory component
    /// differs by system (Glibc gives `ENOTDIR`, seen by experiment; Darwin `ELOOP`), so a link is told by `isLink` (`fstatat` with no
    /// follow on the name) alone, never by the errno; an `ELOOP` from anything else is reported as `ENOTDIR`.
    private func openParent(_ parts: [String], path: String, creating: Bool) throws -> Int32 {
        var directory = try openRoot(creating: false)
        var walked = ""
        for part in parts.dropLast() {
            walked += walked.isEmpty ? part : "/" + part
            var next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT, creating {
                if mkdirat(directory, part, 0o777) == 0 || errno == EEXIST {
                    next = openat(directory, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
            }
            guard next >= 0 else {
                let code = errno
                let linked = Self.isLink(directory, part)
                _ = close(directory)
                if linked { throw LaneTreeRefusal.link(path, at: walked) }
                throw LaneFileError(code: code == ELOOP ? ENOTDIR : code, operation: "open", path: fullPath(path))
            }
            _ = close(directory)
            directory = next
        }
        return directory
    }

    fileprivate static func isLink(_ directory: Int32, _ name: String) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
            && UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFLNK)
    }

    /// The seam's walk: every directory component a directory by `lstat` through the seam; with `creating`, a missing
    /// one made through the seam. A link is a refusal; a file is `ENOTDIR`.
    private func checkParents(_ parts: [String], path: String, creating: Bool) throws {
        try checkRoot(creating: false)
        var walked = ""
        for part in parts.dropLast() {
            walked += walked.isEmpty ? part : "/" + part
            let prefix = fullPath(walked)
            let status: LaneFileStatus
            do {
                status = try base.lstat(prefix)
            } catch let failure as LaneFileError where failure.code == ENOENT && creating {
                do {
                    try base.createDirectory(prefix)
                } catch let raced as LaneFileError where raced.code == EEXIST {
                    // Made meanwhile: looked at below like any other.
                }
                status = try base.lstat(prefix)
            }
            switch status.kind {
            case .directory: continue
            case .symlink: throw LaneTreeRefusal.link(path, at: walked)
            case .regular, .other: throw LaneFileError(code: ENOTDIR, operation: "open", path: fullPath(path))
            }
        }
    }

    // MARK: Reads

    /// What `lstat` says of the object itself (`fstatat` with `AT_SYMLINK_NOFOLLOW`).
    func status(_ path: String) throws -> LaneFileStatus {
        let parts = try validated(path)
        guard live else {
            try checkParents(parts, path: path, creating: false)
            return try base.lstat(fullPath(path))
        }
        let parent = try openParent(parts, path: path, creating: false)
        defer { _ = close(parent) }
        var info = stat()
        guard fstatat(parent, parts[parts.count - 1], &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw LaneFileError(code: errno, operation: "lstat", path: fullPath(path))
        }
        return Self.statusOf(info)
    }

    /// `LiveLaneFileSystem.lstat`'s reading of a `stat`.
    fileprivate static func statusOf(_ info: stat) -> LaneFileStatus {
        let kind: LaneFileStatus.Kind
        switch UInt32(info.st_mode) & UInt32(S_IFMT) {
        case UInt32(S_IFREG): kind = .regular
        case UInt32(S_IFLNK): kind = .symlink
        case UInt32(S_IFDIR): kind = .directory
        default: kind = .other
        }
        #if canImport(Darwin)
        let mtime = TimeInterval(info.st_mtimespec.tv_sec)
            + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000
        // SF_DATALESS, spelled out: older SDKs do not export it.
        let dataless = info.st_flags & 0x4000_0000 != 0
        #else
        let mtime = TimeInterval(info.st_mtim.tv_sec)
            + TimeInterval(info.st_mtim.tv_nsec) / 1_000_000_000
        let dataless = false
        #endif
        return LaneFileStatus(
            kind: kind, size: UInt64(max(0, info.st_size)), mtime: mtime,
            permissions: UInt16(UInt32(info.st_mode) & 0o7777), dataless: dataless)
    }

    /// A link's own text (`readlinkat`): what the capture records for it.
    func linkTarget(_ path: String) throws -> String {
        let parts = try validated(path)
        guard live else {
            try checkParents(parts, path: path, creating: false)
            return try base.readlink(fullPath(path))
        }
        let parent = try openParent(parts, path: path, creating: false)
        defer { _ = close(parent) }
        var capacity = 1024
        while true {
            var buffer = [CChar](repeating: 0, count: capacity)
            let count = readlinkat(parent, parts[parts.count - 1], &buffer, capacity)
            guard count >= 0 else {
                throw LaneFileError(code: errno, operation: "readlink", path: fullPath(path))
            }
            if count < capacity {
                return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            }
            capacity *= 4
        }
    }

    /// The object opened for reading, never through a link (`openat` with `O_NOFOLLOW`), and only a regular file.
    func openFile(_ path: String) throws -> any LaneFileReader {
        let parts = try validated(path)
        guard live else {
            try checkParents(parts, path: path, creating: false)
            return try base.open(fullPath(path))
        }
        let opened = try openRegular(parts, path: path)
        return LiveLaneFileReader(fd: opened.fd, path: fullPath(path))
    }

    /// H3 (h3-lane-fix-1, review S2-1): the regular file at `path` opened for reading, and its size, both from the
    /// OPENED descriptor (`fstat`), as `LaneCapturer.openListed` does: `O_NOFOLLOW` (a link is not opened),
    /// `O_NONBLOCK` (opening a FIFO never waits for a writer; on a regular file it changes nothing, since a read of
    /// one never blocks), `O_NOCTTY` (a terminal device never becomes the controlling one). Anything but a regular
    /// file (a FIFO, a device, a socket, a directory, swapped in since a caller's `fstatat`) is closed unread and
    /// fails with `EINVAL`.
    private func openRegular(_ parts: [String], path: String) throws -> (fd: Int32, size: UInt64) {
        let parent = try openParent(parts, path: path, creating: false)
        defer { _ = close(parent) }
        let fd = openat(
            parent, parts[parts.count - 1], O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
        guard fd >= 0 else { throw LaneFileError(code: errno, operation: "open", path: fullPath(path)) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            _ = close(fd)
            throw LaneFileError(code: code, operation: "fstat", path: fullPath(path))
        }
        guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
            _ = close(fd)
            throw LaneFileError(code: EINVAL, operation: "open (not a regular file)", path: fullPath(path))
        }
        return (fd, UInt64(max(0, info.st_size)))
    }

    /// The file's bytes, read in pieces of at most `LaneBackup.pieceBytes` up to the size `fstat` gave for the opened
    /// descriptor and no further (a file growing meanwhile is read as it was; one shrinking, as far as it goes). Nil
    /// when it cannot be read (a link, a directory, a FIFO or device, nothing there) or is larger than
    /// `LaneCapturer.defaultMaxFileBytes`, the lane's cap on a replicated file (no lane file with bytes is larger).
    /// The seam's form reads what the seam returns, under the same cap.
    func contents(_ path: String) -> Data? {
        let cap = LaneCapturer.defaultMaxFileBytes
        let reader: any LaneFileReader
        var size = cap
        if live {
            guard let parts = try? validated(path), let opened = try? openRegular(parts, path: path) else {
                return nil
            }
            reader = LiveLaneFileReader(fd: opened.fd, path: fullPath(path))
            guard opened.size <= cap else {
                reader.close()
                return nil
            }
            size = opened.size
        } else {
            guard let opened = try? openFile(path) else { return nil }
            reader = opened
        }
        defer { reader.close() }
        var data = Data()
        while UInt64(data.count) < size {
            let want = Int(min(UInt64(LaneBackup.pieceBytes), size - UInt64(data.count)))
            guard let piece = try? reader.read(upTo: want) else { return nil }
            if piece.isEmpty { return data }
            data.append(piece)
        }
        if !live {
            // The seam reports no size: one more byte past the cap means the file is over it.
            guard let more = try? reader.read(upTo: 1), more.isEmpty else { return nil }
        }
        return data
    }

    /// The streamed SHA-256 of the file (`LaneBackup.digest` through this gate).
    func digest(_ path: String) throws -> String {
        try LaneBackup.digest(of: fullPath(path), fileSystem: files)
    }

    // MARK: Changes

    /// `contents` at `path` with exactly `permissions`: a temp file beside it, created exclusively, filled, `fchmod`ed
    /// and `fsync`ed, then `renameat` over the path in the same parent descriptor. A link at the path is replaced as an
    /// object, never written through; the change is atomic as before.
    func writeFile(_ path: String, contents: Data, permissions: UInt16) throws {
        let parts = try validated(path)
        let temp = LaneReplica.temporaryPrefix + UUID().uuidString
        let full = fullPath(path)
        guard live else {
            try checkParents(parts, path: path, creating: true)
            let tempPath = parentPath(parts) + "/" + temp
            do {
                try base.createFile(tempPath, contents: contents, permissions: permissions, exclusive: true)
            } catch {
                try? base.remove(tempPath)
                throw error
            }
            do {
                try base.rename(tempPath, to: full)
            } catch {
                try? base.remove(tempPath)
                throw error
            }
            return
        }
        let parent = try openParent(parts, path: path, creating: true)
        defer { _ = close(parent) }
        let fd = openat(
            parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_TRUNC | O_CLOEXEC | O_NOFOLLOW, mode_t(permissions))
        guard fd >= 0 else { throw LaneFileError(code: errno, operation: "open", path: full) }
        do {
            try Self.fill(fd, with: contents, permissions: permissions, path: full)
        } catch {
            _ = close(fd)
            _ = unlinkat(parent, temp, 0)
            throw error
        }
        _ = close(fd)
        guard renameat(parent, temp, parent, parts[parts.count - 1]) == 0 else {
            let code = errno
            _ = unlinkat(parent, temp, 0)
            throw LaneFileError(code: code, operation: "rename", path: full)
        }
    }

    /// `LiveLaneFileSystem.createFile`'s write, `fchmod` (the umask narrowed the mode) and `fsync`.
    private static func fill(_ fd: Int32, with contents: Data, permissions: UInt16, path: String) throws {
        var offset = 0
        while offset < contents.count {
            let written = contents.withUnsafeBytes { raw -> Int in
                write(fd, raw.baseAddress! + offset, contents.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw LaneFileError(code: errno, operation: "write", path: path)
            }
            offset += written
        }
        guard fchmod(fd, mode_t(permissions)) == 0 else {
            throw LaneFileError(code: errno, operation: "fchmod", path: path)
        }
        guard fsync(fd) == 0 else { throw LaneFileError(code: errno, operation: "fsync", path: path) }
    }

    /// A link at `path` with `target` as its text, made as an object (`symlinkat` beside the path, then `renameat` over
    /// it); the target is never resolved.
    func createSymbolicLink(_ path: String, target: String) throws {
        let parts = try validated(path)
        // Review S5-4: never a link cut short at a NUL (`symlinkat` stops there), whoever asks for it.
        guard !target.utf8.contains(0) else { throw LaneTreeRefusal.target(path) }
        let temp = LaneReplica.temporaryPrefix + UUID().uuidString
        let full = fullPath(path)
        guard live else {
            try checkParents(parts, path: path, creating: true)
            let tempPath = parentPath(parts) + "/" + temp
            try base.createSymbolicLink(tempPath, target: target)
            do {
                try base.rename(tempPath, to: full)
            } catch {
                try? base.remove(tempPath)
                throw error
            }
            return
        }
        let parent = try openParent(parts, path: path, creating: true)
        defer { _ = close(parent) }
        guard symlinkat(target, parent, temp) == 0 else {
            throw LaneFileError(code: errno, operation: "symlink", path: full)
        }
        guard renameat(parent, temp, parent, parts[parts.count - 1]) == 0 else {
            let code = errno
            _ = unlinkat(parent, temp, 0)
            throw LaneFileError(code: code, operation: "rename", path: full)
        }
    }

    /// Unlinks a file or a link (as itself); never a directory.
    func unlink(_ path: String) throws {
        let parts = try validated(path)
        guard live else {
            try checkParents(parts, path: path, creating: false)
            try base.remove(fullPath(path))
            return
        }
        let parent = try openParent(parts, path: path, creating: false)
        defer { _ = close(parent) }
        guard unlinkat(parent, parts[parts.count - 1], 0) == 0 else {
            throw LaneFileError(code: errno, operation: "unlink", path: fullPath(path))
        }
    }

    /// `renameat` between the two parents' descriptors; the destination's missing directories are made first (as the
    /// path form made them before the rename), then the source's parent is walked.
    func rename(_ from: String, to: String) throws {
        let source = try validated(from)
        let destination = try validated(to)
        guard live else {
            try checkParents(destination, path: to, creating: true)
            try checkParents(source, path: from, creating: false)
            try base.rename(fullPath(from), to: fullPath(to))
            return
        }
        let destinationParent = try openParent(destination, path: to, creating: true)
        defer { _ = close(destinationParent) }
        let sourceParent = try openParent(source, path: from, creating: false)
        defer { _ = close(sourceParent) }
        guard renameat(
            sourceParent, source[source.count - 1], destinationParent, destination[destination.count - 1]) == 0
        else {
            throw LaneFileError(code: errno, operation: "rename", path: fullPath(from))
        }
    }

    /// Removes each directory above `path` that is empty, deepest first, with `unlinkat(AT_REMOVEDIR)` in its parent's
    /// descriptor (an empty directory only; a link fails with `ENOTDIR` and is left); stops at the first it does not
    /// remove. Descriptors in both modes: the path form never went through the seam either.
    func removeEmptyParents(of path: String) {
        guard let parts = Self.components(path), parts.count > 1 else { return }
        for depth in stride(from: parts.count - 1, to: 0, by: -1) {
            let directory = Array(parts[0..<depth])
            guard let parent = try? openParent(directory, path: path, creating: false) else { return }
            let removed = unlinkat(parent, directory[directory.count - 1], AT_REMOVEDIR) == 0
            _ = close(parent)
            if !removed { return }
        }
    }

    /// Removes the object at `path` and, when it is a directory, everything below it. A link is unlinked as itself
    /// (never followed), and every directory is opened `O_DIRECTORY | O_NOFOLLOW` relative to its parent and emptied
    /// through its own descriptor, so nothing outside the tree is reached, even where a directory is swapped for a link
    /// meanwhile (the swap fails the open). Nothing there is not a failure.
    func removeTree(_ path: String) throws {
        let parts = try validated(path)
        let parent: Int32
        do {
            parent = try openParent(parts, path: path, creating: false)
        } catch let failure as LaneFileError where failure.code == ENOENT || failure.code == ENOTDIR {
            return
        }
        defer { _ = close(parent) }
        // Review S3-3: the removal stays on the volume of the directory holding the path; a directory on another
        // (something mounted there) is left whole, and the removal fails with `EXDEV`.
        var parentInfo = stat()
        guard fstat(parent, &parentInfo) == 0 else {
            throw LaneFileError(code: errno, operation: "remove", path: fullPath(path))
        }
        let code = Self.removeEntry(
            parent, Array(parts[parts.count - 1].utf8CString), device: parentInfo.st_dev, depth: 0)
        guard code == 0 || code == ENOENT else {
            throw LaneFileError(code: code, operation: "remove", path: fullPath(path))
        }
    }

    /// Directory descriptors one removal holds at once, the top's own included (h3-sdk-fix-8, S7-6: the walk had no bound
    /// but its depth, 256 levels with one descriptor each, and failed there with `ELOOP`). A directory met when this many
    /// are open is not opened: it is MOVED UP by an exclusive rename in its held parent and emptied afterwards, so a
    /// chain of any depth is removed with at most this many descriptors plus one (the duplicate a listing reads
    /// through, or the holding folder's while a folder is moved). h3-sdk-fix-9: moved into the top's holding folder
    /// (`removalHoldingName`) and walked from there once (`emptyRemovalTop`), no longer found by another pass over the
    /// top's listing.
    private static let maxHeldRemovalLevels = 16
    /// h3-sdk-fix-9 (review sdk-5, S8-6): folders one removal moves up before it gives up with `EBUSY` (the round-8 bound
    /// of 10,000 passes over the top's listing is gone, with the passes: see `emptyRemovalTop`). A tree that needs more
    /// is one another writer keeps deepening while it is removed; an honest one needs about one move per 14 levels of
    /// each deep branch.
    private static let maxRemovalMoves = 1 << 20
    /// h3-sdk-fix-9 (review sdk-5, S8-7): where a folder moved up goes: the folder `.nucleic` in the top
    /// (`HydrangeaProtectedNames.nucleicDirectory`). It is on the top's own volume (the move is a rename), it is removed
    /// with the top, and it is where the capture never looks: `LaneCapturer.isGitInternal` leaves out every path with a
    /// `.nucleic` component at any depth, from git's listing and from the disk walk alike, and a root lane's gate refuses
    /// such a name from a peer. So a moved folder a failure or a crash leaves behind is never captured as lane content
    /// and never sent to a peer, and the next removal of the same path (the next rollback, the next removal of the
    /// lane's folder) removes it with the rest. Round 8 put it directly in the top, as `.nucleic-rm-<UUID>`, which the
    /// capture listed.
    private static let removalHoldingName: [CChar] = Array(HydrangeaProtectedNames.nucleicDirectory.utf8CString)
    /// The name a moved folder gets in the holding folder: this prefix and a fresh UUID.
    private static let removalMovedPrefix = ".nucleic-rm-"

    /// The folders one removal moved up and has not walked yet, and how many it moved in all.
    private struct RemovalMoves {
        var pending: [[CChar]] = []
        var count = 0
    }

    /// `removeTree`'s step: 0 or the errno of the FIRST failure, after everything that could be removed was (h3-sdk-fix-8,
    /// S7-6: it used to stop at the first failure, leaving the rest of the tree). A link or a file is unlinked as itself,
    /// never followed; a directory is opened `O_NOFOLLOW` relative to its parent and its `st_dev` compared; one whose
    /// `st_dev` is not `device` is never entered (`EXDEV`, and the walk goes on with its siblings). Every entry that
    /// cannot be removed stays where it is (so do the folders above it); nothing is moved but a directory at the
    /// descriptor bound (see `maxHeldRemovalLevels`), and that stays below the top. `depth` is 0 for every caller (the
    /// parameter is kept for their call sites; the walk has no depth limit any more).
    private static func removeEntry(_ parent: Int32, _ name: [CChar], device: dev_t, depth: Int) -> Int32 {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno }
        guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFDIR) else {
            return unlinkat(parent, name, 0) == 0 ? 0 : errno
        }
        guard info.st_dev == device else { return EXDEV }
        let top = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard top >= 0 else { return errno }
        noteRemovalHeld(1)
        defer {
            _ = close(top)
            noteRemovalHeld(-1)
        }
        // The directory opened is the one looked at: still on `device` (a mount swapped in since is not entered).
        var opened = stat()
        guard fstat(top, &opened) == 0 else { return errno }
        guard opened.st_dev == device else { return EXDEV }
        makeOwnerWritable(top, opened)
        let first = emptyRemovalTop(top, device: device)
        guard first == 0 else { return first }
        return unlinkat(parent, name, AT_REMOVEDIR) == 0 ? 0 : errno
    }

    /// Empties the directory open at `top` (h3-sdk-fix-9, review sdk-5, S8-6 and S8-7). The top is listed ONCE and each
    /// entry removed (`removeBelow`). A folder met at the descriptor bound is moved into the top's holding folder
    /// (`removalHoldingName`, `moveUp`) and put on a list; each folder on the list is then walked from there, once
    /// (what that walk moves goes on the same list). Nothing is listed again to look for names: a name another writer
    /// makes in a folder after the walk listed it is not chased (that folder's removal fails, `ENOTEMPTY`, and is
    /// reported), so no writer can keep the walk busy with new names. The bound: every folder of the tree is opened and
    /// listed once, a moved one at most once more (when the top's own entry for the holding folder was walked before
    /// the list reached it), so the work is linear in the tree as it stands when each folder is listed; and at most
    /// `maxRemovalMoves` moves (`EBUSY` past them). The holding folder is removed last, when the walk made or used it.
    /// An entry of the top's listing whose walk failed counts only if it is still there at the end (the holding
    /// folder's own walk can fail with `ENOTEMPTY` because a move from inside it landed there after its listing; the
    /// list then walks that folder and the holding folder goes). 0, or the first failure.
    private static func emptyRemovalTop(_ top: Int32, device: dev_t) -> Int32 {
        let listed = listChildren(of: top)
        guard listed.error == 0 else { return listed.error }
        var failed: [(name: [CChar], code: Int32)] = []
        var moves = RemovalMoves()
        for child in listed.names {
            let code = removeBelow(top, child, top: top, device: device, held: 1, moves: &moves)
            if code != 0, code != ENOENT { failed.append((child, code)) }
        }
        var first: Int32 = 0
        while let name = moves.pending.popLast() {
            let code = removeMoved(name, top: top, device: device, moves: &moves)
            if code != 0, code != ENOENT, first == 0 { first = code }
        }
        if moves.count > 0, unlinkat(top, removalHoldingName, AT_REMOVEDIR) != 0 {
            let code = errno
            if code != ENOENT, first == 0 { first = code }
        }
        for entry in failed where first == 0 {
            var info = stat()
            if fstatat(top, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT { first = entry.code }
        }
        return first
    }

    /// A folder `moveUp` put in the top's holding folder, walked from there (the top's and the holding folder's
    /// descriptors held: `held` 2), once. `ENOENT` when it, or the holding folder, is gone already (the top's own entry
    /// for the holding folder was walked after the move and removed it).
    private static func removeMoved(_ name: [CChar], top: Int32, device: dev_t, moves: inout RemovalMoves) -> Int32 {
        let holding = openat(top, removalHoldingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard holding >= 0 else { return errno }
        noteRemovalHeld(1)
        defer {
            _ = close(holding)
            noteRemovalHeld(-1)
        }
        var info = stat()
        guard fstat(holding, &info) == 0 else { return errno }
        guard info.st_dev == device else { return EXDEV }
        return removeBelow(holding, name, top: top, device: device, held: 2, moves: &moves)
    }

    /// One entry below the top: 0 (gone), or the errno of the first failure inside it, after the rest of it was removed.
    /// `held`: the directory descriptors open now (the top's and one per level down to `parent`). `moves`: the folders
    /// this removal moved up (`moveUp`), for `emptyRemovalTop` to walk.
    private static func removeBelow(
        _ parent: Int32, _ name: [CChar], top: Int32, device: dev_t, held: Int, moves: inout RemovalMoves
    ) -> Int32 {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno }
        guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFDIR) else {
            return unlinkat(parent, name, 0) == 0 ? 0 : errno
        }
        guard info.st_dev == device else { return EXDEV }
        if held >= maxHeldRemovalLevels {
            return moveUp(name, in: parent, info: info, top: top, device: device, moves: &moves)
        }
        let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return errno }
        noteRemovalHeld(1)
        defer {
            _ = close(directory)
            noteRemovalHeld(-1)
        }
        var opened = stat()
        guard fstat(directory, &opened) == 0 else { return errno }
        guard opened.st_dev == device else { return EXDEV }
        makeOwnerWritable(directory, opened)
        let listed = listChildren(of: directory)
        guard listed.error == 0 else { return listed.error }
        var first: Int32 = 0
        for child in listed.names {
            let code = removeBelow(directory, child, top: top, device: device, held: held + 1, moves: &moves)
            if code != 0, code != ENOENT, first == 0 { first = code }
        }
        guard first == 0 else { return first }
        return unlinkat(parent, name, AT_REMOVEDIR) == 0 ? 0 : errno
    }

    /// h3-sdk-fix-9 (the honest-use loss in review sdk-5 §4: an adoption refused for good while a rollback path holds a
    /// read-only folder): a folder the walk is emptying whose owner may not read, write or search it (`chmod -w`; Go
    /// makes its module cache 0555) is first given the owner's three bits, with `fchmod` on the walk's OWN descriptor
    /// of it (opened `O_NOFOLLOW`, its device checked: never through a link, never on another volume), so its entries
    /// can be unlinked. Nothing else of the mode changes; a folder the host does not own fails the call (`EPERM`, left
    /// as it is) and its removal fails as before. A folder whose removal still fails (something in it no mode helps)
    /// keeps the bits added. Nothing above the removed path is changed. What remains: an entry the host does not own,
    /// one with an immutable flag (`chflags uchg`, `chattr +i`), a read-only mount, a folder the walk cannot open (no
    /// read bit for its owner: there is no descriptor to change it through, and a change by name would follow a link
    /// swapped in), and a removed path whose parent the host may not write.
    private static func makeOwnerWritable(_ directory: Int32, _ info: stat) {
        let mode = UInt32(info.st_mode) & 0o7777
        guard mode & 0o700 != 0o700 else { return }
        _ = fchmod(directory, mode_t(mode | 0o700))
    }

    /// The names in the directory open at `directory` (`.` and `..` left out), read through a duplicate so `directory`
    /// stays its own descriptor for the `*at` calls, from the start (the duplicate shares the offset). The duplicate is
    /// closed before this returns.
    private static func listChildren(of directory: Int32) -> (names: [[CChar]], error: Int32) {
        let listing = dup(directory)
        guard listing >= 0 else { return ([], errno) }
        noteRemovalHeld(1)
        defer { noteRemovalHeld(-1) }
        guard let stream = fdopendir(listing) else {
            let code = errno
            _ = close(listing)
            return ([], code)
        }
        rewinddir(stream)
        var children: [[CChar]] = []
        while let entry = readdir(stream) {
            let child = withUnsafeBytes(of: entry.pointee.d_name) { (raw: UnsafeRawBufferPointer) -> [CChar] in
                let bytes = raw.prefix(while: { $0 != 0 })
                return bytes.map { CChar(bitPattern: $0) } + [CChar(0)]
            }
            if child == [0x2E, 0] || child == [0x2E, 0x2E, 0] { continue }
            children.append(child)
        }
        _ = closedir(stream)
        #if DEBUG
        // h3-sdk-fix-9: the tests count the listings, and may play a writer that makes a name right after one.
        LaneRemovalProbe.peak?.noteListing()
        LaneRemovalProbe.afterListing?(directory)
        #endif
        return (children, 0)
    }

    /// Moves the directory `name` of the folder open at `parent` (`info`: its `fstatat`) into the top's holding folder
    /// (`openHolding`, h3-sdk-fix-9) under a fresh name that nothing holds (`removalMovedPrefix` + a UUID), without
    /// replacing anything, and puts it on `moves` to be walked from there. Darwin: `renameatx_np` with `RENAME_EXCL`
    /// (atomic). h3-sdk-fix-9 (review sdk-5, S8-4): where the volume does not support that flag (the call fails with
    /// `ENOTSUP`, `EOPNOTSUPP` or `EINVAL`; expected on SMB, NFS, exFAT and msdos volumes) Darwin falls back to what
    /// every other platform does (`lookThenRename`) for the rest of this move, so a deep tree is removed there as round 7
    /// removed it. Neither name is resolved through a link: both are single components relative to held descriptors.
    /// 0, or the errno (a move across a mount is `EXDEV`; `EBUSY` past `maxRemovalMoves`).
    ///
    /// What the look-then-rename can and cannot guarantee against a concurrent writer: between the look and the rename
    /// another writer could make an entry at the fresh name (122 random bits it would have to guess); `renameat` then
    /// replaces it if it is an empty folder, and fails for anything else (`ENOTEMPTY`, `EEXIST`, `ENOTDIR`: reported as
    /// the walk's failure). What could be replaced is an empty folder inside the holding folder, itself inside the tree
    /// being removed: nothing outside the removal is ever replaced, on any volume.
    ///
    /// Moving a folder to another parent needs write permission on the folder itself (its `..`), so one that is not
    /// owner-writable is made so first (`makeOwnerWritable`, through its own `O_NOFOLLOW` descriptor, opened and closed
    /// before the holding folder is opened).
    private static func moveUp(
        _ name: [CChar], in parent: Int32, info: stat, top: Int32, device: dev_t, moves: inout RemovalMoves
    ) -> Int32 {
        guard moves.count < maxRemovalMoves else { return EBUSY }
        if UInt32(info.st_mode) & 0o700 != 0o700 {
            let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if directory >= 0 {
                noteRemovalHeld(1)
                var opened = stat()
                if fstat(directory, &opened) == 0, opened.st_dev == device { makeOwnerWritable(directory, opened) }
                _ = close(directory)
                noteRemovalHeld(-1)
            }
        }
        let holding = openHolding(in: top, device: device)
        guard holding.descriptor >= 0 else { return holding.error }
        noteRemovalHeld(1)
        defer {
            _ = close(holding.descriptor)
            noteRemovalHeld(-1)
        }
        #if canImport(Darwin)
        var exclusive = true
        #endif
        var code: Int32 = EEXIST
        var fresh: [CChar] = []
        for _ in 0..<3 where code == EEXIST {
            fresh = Array((removalMovedPrefix + UUID().uuidString).utf8CString)
            #if canImport(Darwin)
            if exclusive {
                code = exclusiveRename(name, in: parent, to: fresh, in: holding.descriptor)
                guard code == ENOTSUP || code == EOPNOTSUPP || code == EINVAL else { continue }
                exclusive = false
            }
            #endif
            code = lookThenRename(name, in: parent, to: fresh, in: holding.descriptor)
        }
        guard code == 0 else { return code }
        moves.count += 1
        moves.pending.append(fresh)
        return 0
    }

    #if canImport(Darwin)
    /// `renameatx_np` with `RENAME_EXCL` (`<stdio.h>`'s 0x00000004, spelled as its value: the macro's import is not
    /// relied on): 0 or the errno. DEBUG only: `LaneRemovalProbe.exclusiveRenameUnsupported` makes it answer `ENOTSUP`
    /// without calling, as a volume without the flag does (the tests' seam for the fallback).
    private static func exclusiveRename(
        _ name: [CChar], in parent: Int32, to fresh: [CChar], in holding: Int32
    ) -> Int32 {
        #if DEBUG
        if LaneRemovalProbe.exclusiveRenameUnsupported { return ENOTSUP }
        #endif
        return renameatx_np(parent, name, holding, fresh, 0x0000_0004) == 0 ? 0 : errno
    }
    #endif

    /// The move where no exclusive rename is (every platform but Darwin, and Darwin's fallback): `fstatat` must find
    /// nothing at `fresh` in `holding`, then `renameat` (not atomic: see `moveUp` for what that can and cannot
    /// guarantee). 0, `EEXIST` (something is there: the caller tries another name), or the errno.
    private static func lookThenRename(
        _ name: [CChar], in parent: Int32, to fresh: [CChar], in holding: Int32
    ) -> Int32 {
        var existing = stat()
        if fstatat(holding, fresh, &existing, AT_SYMLINK_NOFOLLOW) == 0 { return EEXIST }
        guard errno == ENOENT else { return errno }
        return renameat(parent, name, holding, fresh) == 0 ? 0 : errno
    }

    /// The top's holding folder (`removalHoldingName`), opened `O_DIRECTORY | O_NOFOLLOW` in the top's descriptor and
    /// checked to be on `device`; made (mode 0700) when missing. Something that is not a folder standing at the name (a
    /// file, a link: never followed) is in the top, which is being removed: it is unlinked as itself first. A holding
    /// folder that is not owner-writable is made so (`makeOwnerWritable`). The descriptor, or -1 and the errno (a
    /// folder there that cannot be opened, or one on another volume: `EXDEV`).
    private static func openHolding(in top: Int32, device: dev_t) -> (descriptor: Int32, error: Int32) {
        for attempt in 0..<2 {
            let holding = openat(top, removalHoldingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if holding >= 0 {
                var info = stat()
                let code: Int32 = fstat(holding, &info) != 0 ? errno : (info.st_dev != device ? EXDEV : 0)
                guard code == 0 else {
                    _ = close(holding)
                    return (-1, code)
                }
                makeOwnerWritable(holding, info)
                return (holding, 0)
            }
            let code = errno
            guard attempt == 0 else { return (-1, code) }
            if code != ENOENT {
                var info = stat()
                guard fstatat(top, removalHoldingName, &info, AT_SYMLINK_NOFOLLOW) == 0,
                    UInt32(info.st_mode) & UInt32(S_IFMT) != UInt32(S_IFDIR),
                    unlinkat(top, removalHoldingName, 0) == 0
                else { return (-1, code) }
            }
            if mkdirat(top, removalHoldingName, 0o700) != 0 {
                let made = errno
                if made != EEXIST { return (-1, made) }
            }
        }
        return (-1, EIO)
    }

    /// DEBUG only: tells the tests' probe (`LaneRemovalProbe`) that a removal opened (+1) or closed (-1) a descriptor.
    @inline(__always)
    private static func noteRemovalHeld(_ change: Int) {
        #if DEBUG
        LaneRemovalProbe.peak?.note(change)
        #endif
    }
}

#if DEBUG
/// DEBUG only (h3-sdk-fix-8, S7-6): a test sets `LaneRemovalProbe.peak` (a task-local value) around a rollback and reads,
/// after it, the most descriptors a removal held at once. Nothing of it exists in a release build.
enum LaneRemovalProbe {
    @TaskLocal static var peak: LaneRemovalPeak?
    /// h3-sdk-fix-9 (S8-4): true makes Darwin's exclusive rename answer `ENOTSUP` without calling it, as a volume
    /// without `RENAME_EXCL` does, so the move-up's fallback runs. Nothing reads it on other platforms (they always look,
    /// then rename).
    @TaskLocal static var exclusiveRenameUnsupported = false
    /// h3-sdk-fix-9 (S8-6): called with the descriptor of each folder the walk has just listed (a test playing another
    /// writer that makes a name there after the listing).
    @TaskLocal static var afterListing: (@Sendable (Int32) -> Void)?
}

final class LaneRemovalPeak: @unchecked Sendable {
    private let state = Mutex<(current: Int, peak: Int, listings: Int)>((current: 0, peak: 0, listings: 0))

    func note(_ change: Int) {
        state.withLock {
            $0.current += change
            $0.peak = max($0.peak, $0.current)
        }
    }

    /// h3-sdk-fix-9: a folder was listed.
    func noteListing() {
        state.withLock { $0.listings += 1 }
    }

    /// The most descriptors held at once.
    var peak: Int { state.withLock { $0.peak } }
    /// h3-sdk-fix-9: the folders listed (one per listing).
    var listings: Int { state.withLock { $0.listings } }
}
#endif

/// H3: the tree gate as a `LaneFileSystem`, for `LaneBackup`, which takes full paths. A path below the gate's root is
/// READ through the gate (a refusal there is `ELOOP`); a change below it is refused (`EPERM`: a backup never changes
/// the tree); any other path (the backup root) goes to the replica's own file system.
private struct LaneGatedFileSystem: LaneFileSystem {
    let gate: LaneTreeGate
    /// h3-sdk-fix-4-p1 (review 2, S5-3): the one folder outside the tree this file system reaches (the backup root);
    /// any other path, neither below the tree's root nor below this, is refused (`EPERM`): fail closed.
    var outsideRoot: String? = nil

    private static func gated<T>(_ path: String, _ operation: String, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch is LaneTreeRefusal {
            throw LaneFileError(code: ELOOP, operation: operation, path: path)
        }
    }

    private func outside(_ paths: String..., operation: String) throws {
        if paths.contains(where: { gate.relative($0) != nil || !isAllowedOutside($0) }) {
            throw LaneFileError(code: EPERM, operation: operation, path: paths[0])
        }
    }

    /// Whether `path` (not below the tree) lies below `outsideRoot`, compared on lexical bytes.
    private func isAllowedOutside(_ path: String) -> Bool {
        guard let outsideRoot, let lexical = HydrangeaPathBytes.lexical(path),
            let root = HydrangeaPathBytes.lexical(outsideRoot)
        else { return false }
        return HydrangeaPathBytes.isInside(lexical, root)
    }

    /// A path not below the tree: the base's, when it is below `outsideRoot`; refused otherwise.
    private func passOutside<T>(_ path: String, _ operation: String, _ body: () throws -> T) throws -> T {
        guard isAllowedOutside(path) else { throw LaneFileError(code: EPERM, operation: operation, path: path) }
        return try body()
    }

    func lstat(_ path: String) throws -> LaneFileStatus {
        guard let relative = gate.relative(path) else { return try passOutside(path, "lstat") { try gate.base.lstat(path) } }
        return try Self.gated(path, "lstat") { try gate.status(relative) }
    }

    func open(_ path: String) throws -> any LaneFileReader {
        guard let relative = gate.relative(path) else { return try passOutside(path, "open") { try gate.base.open(path) } }
        return try Self.gated(path, "open") { try gate.openFile(relative) }
    }

    func readlink(_ path: String) throws -> String {
        guard let relative = gate.relative(path) else {
            return try passOutside(path, "readlink") { try gate.base.readlink(path) }
        }
        return try Self.gated(path, "readlink") { try gate.linkTarget(relative) }
    }

    func rename(_ from: String, to: String) throws {
        try outside(from, to, operation: "rename")
        try gate.base.rename(from, to: to)
    }

    func remove(_ path: String) throws {
        try outside(path, operation: "unlink")
        try gate.base.remove(path)
    }

    func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws {
        try outside(path, operation: "open")
        try gate.base.createFile(path, contents: contents, permissions: permissions, exclusive: exclusive)
    }

    func createSymbolicLink(_ path: String, target: String) throws {
        try outside(path, operation: "symlink")
        try gate.base.createSymbolicLink(path, target: target)
    }

    func createDirectory(_ path: String) throws {
        try outside(path, operation: "mkdir")
        try gate.base.createDirectory(path)
    }
}

/// h3-sdk-fix-4-p1 (lane review 2, S1-A): a lane's folder as the node creates, moves, lists and removes it, reached
/// with the SAME walk the replica's gate uses (`LaneTreeGate`: the anchor opened by its path, every folder from it
/// down to the lane opened `O_DIRECTORY | O_NOFOLLOW`). Every operation here acts through descriptors of that walk
/// (`mkdirat`, `renameat`, `unlinkat`, the gate's recursive removal that unlinks a link as itself and enters no other
/// volume), so a link swapped in after a check is never followed. A folder that is not reachable without passing a
/// link (`refusal`) is left alone by every caller and reported with the readable reason.
package struct LaneFolder: Sendable {
    /// The lane's folder, as the node names it.
    package let root: URL
    private let gate: LaneTreeGate

    /// The folder `root`, reached from `anchor` (nil: the folder is its own anchor, opened by its path).
    package init(root: URL, anchor: URL?) {
        self.root = root
        let walk = LaneTreeGate.rootWalk(from: anchor, to: root)
        gate = LaneTreeGate(
            root: root, anchor: walk.anchor, walk: walk.components, reserved: [], base: LiveLaneFileSystem(),
            unanchored: walk.unanchored)
    }

    /// The folder `root`, reached from the anchor the replica of a lane there would use
    /// (`LaneReplica.anchor(for:checkout:nodeRoot:)`).
    package init(root: URL, checkout: String?, nodeRoot: URL?) {
        self.init(root: root, anchor: LaneReplica.anchor(for: root, checkout: checkout, nodeRoot: nodeRoot))
    }

    /// The components from `anchor` down to `path` (empty: the same folder), or nil when `path` is not below `anchor`
    /// (`LaneTreeGate.relation`: by lexical bytes, else by the identity of the folders). Both absolute. `path` is a
    /// CONFIGURED location (a project's lanes base), so the identity search may resolve each of its prefixes
    /// (h3-sdk-fix-5-q1: never a lane folder's own components; those go through `anchor(for:…)`/`rootWalk`).
    package static func components(of path: String, below anchor: String) -> [String]? {
        LaneTreeGate.relation(of: path, to: anchor, identityWithin: path)
    }

    fileprivate init(root: URL, gate: LaneTreeGate) {
        self.root = root
        self.gate = gate
    }

    /// Nil when the folder is reached from its anchor without passing a link (or is simply not there); else the
    /// readable reason (`the lane's folder is reached through a link: <folder>`, or not below its anchor).
    package var refusal: String? { gate.rootRefusal()?.description }

    /// What stands at the folder's own name: nil when nothing does; `.symlink` for a link (never followed).
    package func kind() throws -> LaneFileStatus.Kind? { try gate.rootKind() }

    /// Creates the folder and any missing folder on the way (`mkdirat` on the walk; a link on the way refuses).
    package func create() throws { try gate.createRoot() }

    /// Removes the folder and everything in it through descriptors. Refused (nothing removed) when a link stands on
    /// the way; a link AT the folder's own name is unlinked as itself.
    package func remove() throws { try gate.removeRoot() }

    /// Moves the folder to `destination` by one `renameat` between the parents' descriptors (`EEXIST` when something
    /// stands there; `EXDEV` across volumes).
    package func move(to destination: LaneFolder) throws { try gate.moveRoot(to: destination.gate) }

    /// A folder directly in this one, on the same walk.
    package func child(_ name: String) -> LaneFolder? {
        guard HydrangeaPathBytes.isComponent(name) else { return nil }
        let path = gate.root.utf8.last == HydrangeaPathBytes.slash ? gate.root + name : gate.root + "/" + name
        return LaneFolder(
            root: URL(fileURLWithPath: path),
            gate: LaneTreeGate(
                root: URL(fileURLWithPath: path), anchor: gate.anchor, walk: gate.walk + [name], reserved: [],
                base: LiveLaneFileSystem(), unanchored: gate.unanchored))
    }

    /// A folder beside this one (same parent, same anchor and walk but its last step).
    package func sibling(_ name: String) -> LaneFolder? {
        guard HydrangeaPathBytes.isComponent(name), let lexical = HydrangeaPathBytes.lexical(gate.root),
            let parent = HydrangeaPathBytes.parent(lexical)
        else { return nil }
        let path = parent.utf8.last == HydrangeaPathBytes.slash ? parent + name : parent + "/" + name
        let walk = gate.walk.isEmpty ? [name] : Array(gate.walk.dropLast()) + [name]
        let anchor = gate.walk.isEmpty ? parent : gate.anchor
        return LaneFolder(
            root: URL(fileURLWithPath: path),
            gate: LaneTreeGate(
                root: URL(fileURLWithPath: path), anchor: anchor, walk: walk, reserved: [],
                base: LiveLaneFileSystem(), unanchored: gate.unanchored))
    }

    /// What stands at `name` directly in the folder (any name, `.git` included); nil when nothing does.
    package func entryKind(_ name: String) throws -> LaneFileStatus.Kind? { try gate.entryKind(name) }

    /// The regular file `name` directly in the folder, at most `limit` bytes; nil otherwise (a link is never opened).
    package func read(_ name: String, limit: Int = 4096) -> Data? { gate.readEntry(name, limit: limit) }

    /// Removes `name` directly in the folder, whatever it is, through descriptors.
    package func removeEntry(_ name: String) throws { try gate.removeChild(name) }

    /// Moves `sourceName` from `source` onto `name` here (`renameat`; a file or link at `name` is replaced).
    package func moveEntry(_ name: String, from source: LaneFolder, named sourceName: String) throws {
        try gate.moveEntry(name, from: source.gate, named: sourceName)
    }

    /// The names directly in the folder, as bytes.
    package func entryNames() throws -> [[UInt8]] { try gate.entryNames() }

    /// Removes the entry named by `bytes` directly in the folder, through descriptors.
    package func removeEntry(bytes name: [UInt8]) throws { try gate.removeChild(bytes: name) }

    /// h3-sdk-fix-10 (P10-4, H3-D235): `contents` at `path` (relative, `/`-separated, validated as the gate validates)
    /// below the folder, with exactly `permissions`, through the walk: missing folders made with `mkdirat`, an exclusive
    /// temp beside the path, `fchmod`, `fsync`, `renameat` over the path. A link at any folder on the way refuses.
    package func writeFile(_ path: String, contents: Data, permissions: UInt16) throws {
        try gate.writeFile(path, contents: contents, permissions: permissions)
    }

    /// h3-sdk-fix-10 (P10-4): a link at `path` with `target` as its text (`symlinkat` beside it, `renameat` over it).
    package func createSymbolicLink(_ path: String, target: String) throws {
        try gate.createSymbolicLink(path, target: target)
    }

    /// h3-sdk-fix-10 (P10-4): removes what stands at `path` (a link as itself; a folder through descriptors, on the
    /// parent's volume only). Nothing there is not a failure.
    package func removeItem(_ path: String) throws { try gate.removeTree(path) }

    /// h3-sdk-fix-10 (P10-4): the kind of what stands at `path` below the folder (nil: nothing), no link followed.
    package func kind(at path: String) throws -> LaneFileStatus.Kind? {
        do { return try gate.status(path).kind } catch let failure as LaneFileError where failure.code == ENOENT { return nil }
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-2): the folder's tree as a `LaneFileSystem` for a reader that takes full paths
    /// (`LaneCapturer`'s seed): a path below the folder is read through the walk (`lstat`, `readlink` and `open` by
    /// descriptors from the anchor, no link followed; a link on the way to the folder or below it fails the call), and
    /// every other path, and every change, is refused (`EPERM`). So a seed reads only what is in the lane's own folder,
    /// whatever is swapped in after the folder's check.
    package var files: any LaneFileSystem { gate.files }

    /// The identity of a folder (`st_dev`, `st_ino`).
    package struct Identity: Equatable, Sendable {
        package let device: UInt64
        package let inode: UInt64
    }

    /// h3-sdk-fix-5-q1 (review sdk-2, B-2): the identity of the folder as the walk reaches it (`fstat` of the
    /// descriptor the walk opened, no link followed below the anchor); nil when it is not reached (missing, a link on
    /// the way, not below its anchor). Two equal answers around a by-path call (git's listing) mean the walk reached
    /// the same folder both times.
    package func identity() -> Identity? {
        gate.rootIdentity().map { Identity(device: $0.device, inode: $0.inode) }
    }

    /// h3-sdk-fix-6-r1 (review sdk-3, F-6 and its cost): the folder's tree HELD open for one seed (`LaneHeldTree`): its
    /// root opened once by the same walk as every access (`LaneTreeGate.openRoot`), the descriptor kept until the
    /// caller's `close()`, its identity taken from that very descriptor. Nil when the folder is not reached so (missing,
    /// a link on the way, not below its anchor).
    package func heldTree() -> LaneHeldTree? {
        guard let directory = gate.openHeldRoot() else { return nil }
        var info = stat()
        guard fstat(directory, &info) == 0 else {
            laneCloseDescriptor(directory)
            return nil
        }
        return LaneHeldTree(
            root: gate.root, descriptor: directory,
            identity: Identity(
                device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino)))
    }
}

/// `close(2)`, spelled for Darwin, Musl and Glibc as `posixRename` is, for a type that has a `close()` of its own
/// (`LaneHeldTree`). h3-sdk-fix-9 (review sdk-5, S8-5): the Musl spelling is new; the `#else` named `Glibc` alone, which a
/// fully static musl build (no Glibc module) could not compile.
private func laneCloseDescriptor(_ descriptor: Int32) {
    #if canImport(Darwin)
    _ = Darwin.close(descriptor)
    #elseif canImport(Musl)
    _ = Musl.close(descriptor)
    #else
    _ = Glibc.close(descriptor)
    #endif
}

/// h3-sdk-fix-6-r1 (review sdk-3, F-6 and its cost section): ONE lane folder's tree held open for the length of one seed,
/// as a read-only `LaneFileSystem` for `LaneCapturer` (full paths below `root`). Made by `LaneFolder.heldTree()`.
///
/// The guarantee is the gate's, by the gate's primitives, with one difference: the root is opened ONCE (the gate's own
/// walk, `LaneTreeGate.openRoot`) and that descriptor is HELD until `close()`, so every read resolves relative to the
/// folder the walk reached at that moment, whatever the folder's PATH names later (a swap of the path, put back in time
/// or not, changes nothing that is read). Below the root, exactly as `LaneTreeGate.openParent` and `openRegular` do it:
/// each directory `openat(parent, name, O_DIRECTORY | O_NOFOLLOW)` in its parent's descriptor (a link there is told by
/// `LaneTreeGate.isLink` and fails the call with `ELOOP`, as the gate's `LaneTreeRefusal` does through
/// `LaneGatedFileSystem`; `ELOOP` from anything else reads `ENOTDIR`); `lstat` is `fstatat(AT_SYMLINK_NOFOLLOW)`, a link's
/// text `readlinkat`, a file `openat(O_NOFOLLOW | O_NONBLOCK | O_NOCTTY)` that must be a regular file by `fstat` of the
/// opened descriptor (`EINVAL` otherwise). Names are validated by the gate's rule (`LaneTreeGate.components`). Nothing
/// below the anchor is ever resolved by path.
///
/// Cost: the directories are held as ONE chain from the root down (the directory of the last call and its ancestors),
/// keyed by the path's components compared as bytes. A call whose directory is in the chain (the end or any ancestor)
/// opens nothing; another closes the chain below the deepest component the two share (deepest first) and opens the rest,
/// each once. `LaneCapturer.seed` reads its listing sorted, so a directory's files and subtrees come together and every
/// directory is opened once. At most `maxHeldDirectories` (32) are held: below that depth a directory is opened for its
/// one call (from the 32nd) and closed right after it, nothing else is closed. With the root and the one file being
/// read, a seed holds at most 34 descriptors. Every descriptor (the chain and the root) is closed by `close()` (also on
/// every path out of the node's seed), and at the latest when the object goes (`deinit`).
///
/// A path not below `root`, and every change, is refused (`EPERM`); every call after `close()` fails `EBADF`.
package final class LaneHeldTree: LaneFileSystem, Sendable {
    /// The most directory descriptors the chain holds.
    package static let maxHeldDirectories = 32

    /// The folder's path as the node names it (a capturer's root): full paths below it are this tree's.
    package let root: String
    /// The held root's identity (`fstat` of the held descriptor).
    package let identity: LaneFolder.Identity
    private let prefix: [UInt8]

    private struct State {
        var root: Int32
        /// The chain: `names[i]` is the component at depth `i + 1`, `descriptors[i]` its open directory.
        var names: [String] = []
        var descriptors: [Int32] = []
        var closed = false
        #if DEBUG
        var directoryOpens = 0
        #endif
    }

    private let state: Mutex<State>

    fileprivate init(root: String, descriptor: Int32, identity: LaneFolder.Identity) {
        self.root = root
        self.identity = identity
        prefix = Array((root + "/").utf8)
        state = Mutex(State(root: descriptor))
    }

    deinit { close() }

    /// Closes every descriptor this tree holds; later calls fail `EBADF`. Idempotent.
    package func close() {
        state.withLock { held in
            guard !held.closed else { return }
            held.closed = true
            while let directory = held.descriptors.popLast() { laneCloseDescriptor(directory) }
            held.names.removeAll()
            laneCloseDescriptor(held.root)
        }
    }

    /// DEBUG builds: how many directories below the root were opened so far (the chain's and the deep ones' alike; the
    /// walk to the root itself not counted). Nil in a release build, which counts nothing.
    package var directoryOpens: Int? {
        #if DEBUG
        return state.withLock { $0.directoryOpens }
        #else
        return nil
        #endif
    }

    /// The validated components of the lane path `path` names below `root`; `EPERM` for a path not below it, `ELOOP`
    /// for a name no lane path may have (as `LaneGatedFileSystem` reports the gate's refusal).
    private func components(_ path: String, _ operation: String) throws -> [String] {
        guard path.utf8.count > prefix.count, path.utf8.starts(with: prefix) else {
            throw LaneFileError(code: EPERM, operation: operation, path: path)
        }
        let relative = String(decoding: path.utf8.dropFirst(prefix.count), as: UTF8.self)
        guard let parts = LaneTreeGate.components(relative) else {
            throw LaneFileError(code: ELOOP, operation: operation, path: path)
        }
        return parts
    }

    /// Runs `body` with the descriptor of the directory `directories` names below the root (the root itself for
    /// none), opened as the type's comment says. Called with the lock held.
    private static func withDirectory<T>(
        _ directories: ArraySlice<String>, path: String, operation: String, in held: inout State,
        _ body: (Int32) throws -> T
    ) throws -> T {
        guard !held.closed else { throw LaneFileError(code: EBADF, operation: operation, path: path) }
        var shared = 0
        while shared < held.names.count, shared < directories.count,
            HydrangeaPathBytes.same(held.names[shared], directories[directories.startIndex + shared])
        {
            shared += 1
        }
        if shared < held.names.count, shared < directories.count {
            // Another branch: the chain below the shared part goes, deepest first.
            while held.names.count > shared {
                held.names.removeLast()
                if let directory = held.descriptors.popLast() { laneCloseDescriptor(directory) }
            }
        }
        var current = shared == 0 ? held.root : held.descriptors[shared - 1]
        var transient: [Int32] = []
        defer { for directory in transient.reversed() { laneCloseDescriptor(directory) } }
        for index in shared..<directories.count {
            let name = directories[directories.startIndex + index]
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let code = errno
            #if DEBUG
            held.directoryOpens += 1
            #endif
            guard next >= 0 else {
                if LaneTreeGate.isLink(current, name) { throw LaneFileError(code: ELOOP, operation: operation, path: path) }
                throw LaneFileError(code: code == ELOOP ? ENOTDIR : code, operation: operation, path: path)
            }
            if held.names.count == index, index < maxHeldDirectories {
                held.names.append(name)
                held.descriptors.append(next)
            } else {
                transient.append(next)
            }
            current = next
        }
        return try body(current)
    }

    package func lstat(_ path: String) throws -> LaneFileStatus {
        let parts = try components(path, "lstat")
        let name = parts[parts.count - 1]
        return try state.withLock { held throws -> LaneFileStatus in
            try Self.withDirectory(parts.dropLast(), path: path, operation: "lstat", in: &held) { directory in
                var info = stat()
                guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    throw LaneFileError(code: errno, operation: "lstat", path: path)
                }
                return LaneTreeGate.statusOf(info)
            }
        }
    }

    package func open(_ path: String) throws -> any LaneFileReader {
        let parts = try components(path, "open")
        let name = parts[parts.count - 1]
        let file = try state.withLock { held throws -> Int32 in
            try Self.withDirectory(parts.dropLast(), path: path, operation: "open", in: &held) { directory in
                let file = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
                guard file >= 0 else { throw LaneFileError(code: errno, operation: "open", path: path) }
                var info = stat()
                guard fstat(file, &info) == 0 else {
                    let code = errno
                    laneCloseDescriptor(file)
                    throw LaneFileError(code: code, operation: "fstat", path: path)
                }
                guard UInt32(info.st_mode) & UInt32(S_IFMT) == UInt32(S_IFREG) else {
                    laneCloseDescriptor(file)
                    throw LaneFileError(code: EINVAL, operation: "open (not a regular file)", path: path)
                }
                return file
            }
        }
        return LiveLaneFileReader(fd: file, path: path)
    }

    package func readlink(_ path: String) throws -> String {
        let parts = try components(path, "readlink")
        let name = parts[parts.count - 1]
        return try state.withLock { held throws -> String in
            try Self.withDirectory(parts.dropLast(), path: path, operation: "readlink", in: &held) { directory in
                var capacity = 1024
                while true {
                    var buffer = [CChar](repeating: 0, count: capacity)
                    let count = readlinkat(directory, name, &buffer, capacity)
                    guard count >= 0 else { throw LaneFileError(code: errno, operation: "readlink", path: path) }
                    if count < capacity {
                        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    }
                    capacity *= 4
                }
            }
        }
    }

    package func rename(_ from: String, to: String) throws {
        throw LaneFileError(code: EPERM, operation: "rename", path: from)
    }

    package func remove(_ path: String) throws {
        throw LaneFileError(code: EPERM, operation: "unlink", path: path)
    }

    package func createFile(_ path: String, contents: Data, permissions: UInt16, exclusive: Bool) throws {
        throw LaneFileError(code: EPERM, operation: "open", path: path)
    }

    package func createSymbolicLink(_ path: String, target: String) throws {
        throw LaneFileError(code: EPERM, operation: "symlink", path: path)
    }

    package func createDirectory(_ path: String) throws {
        throw LaneFileError(code: EPERM, operation: "mkdir", path: path)
    }
}

/// h3-sdk-fix-4-p1: a lane folder an operation left alone because it is not reachable from its anchor without passing
/// a link (`LaneFolder.refusal`, the readable reason).
package struct LaneFolderRefusal: Error, CustomStringConvertible {
    package let description: String

    package init(_ description: String) { self.description = description }
}

/// `rename(2)`: atomic within one filesystem, and it replaces an existing destination (a file or
/// a symlink) rather than failing, which `FileManager.moveItem` would. By path, following links at
/// every directory component: it moves a whole lane (`LaneWorktree`), never a path inside a lane's
/// tree (those go through `LaneTreeGate.rename`).
/// Review S5-3: spelled for Darwin and Glibc, as the whole tree gate is; no Windows form. h3-sdk-fix-9 (review sdk-5,
/// S8-5): and for Musl, the shipped Linux daemon's C library (a fully static build has no Glibc module, so the
/// `#else` alone did not compile there).
func posixRename(_ from: String, _ to: String) -> Int32 {
    #if canImport(Darwin)
    return Darwin.rename(from, to)
    #elseif canImport(Musl)
    return Musl.rename(from, to)
    #else
    return Glibc.rename(from, to)
    #endif
}

/// h3-sdk-fix-7 (item 1, H3-D151): whether a Linux lane root's volume folds letter case. "Folds" unless the volume is
/// KNOWN to keep names that differ only in case apart: its `statfs` `f_type` is in `caseSensitiveLinuxTypes`, and then
/// only the per-directory case-folding flag (`FS_CASEFOLD_FL`) makes it fold. Every other type (FUSE and virtiofs, 9p,
/// NFS, SMB/CIFS, vfat, exfat, ntfs3, ZFS, bcachefs, …), a failing `fstatfs`, and an architecture the call is not spelled
/// for read "folds": the key guard then holds names that differ only in case, which a folding disk cannot keep apart.
/// The table and the rule are pure and compiled on every platform (so the table test runs on the Mac too); only
/// `fileSystemType` makes a system call, and only under Glibc (looked up by name) or Musl (called directly,
/// h3-sdk-fix-9). Darwin does not use this (`fpathconf`).
enum LaneVolumeCase {
    /// `include/uapi/linux/magic.h`: ext2/3/4, xfs, btrfs, tmpfs, ramfs, overlayfs, f2fs. For overlayfs `fstatfs` answers
    /// overlayfs's own magic, and `FS_IOC_GETFLAGS` is forwarded to the real inode, so the flag of the lane root (or one
    /// inherited from a flagged parent) is read; recent kernels can stack it over casefolded layers, and then a flag on a
    /// subfolder only is the stated residual (the same as on any other known type). h3-sdk-fix-8 (S7-8): this sentence said
    /// overlayfs refuses case-insensitive layers, which is not certain for a recent kernel. Not ZFS: a dataset may be created case-insensitive (and nothing cheap
    /// asks); XFS stays in although one made with `-n version=ci` folds ASCII (deprecated; stated residual).
    static let caseSensitiveLinuxTypes: [UInt32: String] = [
        0xEF53: "ext2/ext3/ext4", 0x5846_5342: "xfs", 0x9123_683E: "btrfs", 0x0102_1994: "tmpfs",
        0x8584_58F6: "ramfs", 0x794C_7630: "overlayfs", 0xF2F5_2010: "f2fs",
    ]

    /// The Linux answer: true (folds) unless `fileSystemType` is a known case-sensitive type; for one, `caseFoldFlag`.
    static func linuxFolds(fileSystemType: UInt32?, caseFoldFlag: Bool) -> Bool {
        guard let type = fileSystemType, caseSensitiveLinuxTypes[type] != nil else { return true }
        return caseFoldFlag
    }

    #if canImport(Glibc)
    private typealias FstatfsCall = @convention(c) (Int32, UnsafeMutableRawPointer) -> Int32

    /// `fstatfs(descriptor)`'s `f_type`. Glibc's Swift module declares no `statfs` (h3-sdk-linux-2), so the C function is
    /// looked up by name and called with C's convention; on x86_64 and arm64 glibc's `struct statfs` (120 bytes) starts
    /// with an 8-byte `f_type` (`__fsword_t`, a `long`); the buffer is 256 bytes, 16-byte aligned (an `Int64` array's
    /// storage), larger than the structure and never declared by hand. Only the low 32 bits are kept: every magic number
    /// of the table is a 32-bit value. Nil when the symbol cannot be found (a fully static binary), when the call fails,
    /// and on another architecture (its word size and structure are not checked here).
    static func fileSystemType(_ descriptor: Int32) -> UInt32? {
        #if arch(x86_64) || arch(arm64)
        guard let handle = dlopen(nil, RTLD_NOW) else { return nil }
        defer { _ = dlclose(handle) }
        guard let symbol = dlsym(handle, "fstatfs") else { return nil }
        let call = unsafeBitCast(symbol, to: FstatfsCall.self)
        var buffer = [Int64](repeating: 0, count: 32)
        let result = buffer.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress else { return -1 }
            return call(descriptor, base)
        }
        guard result == 0 else { return nil }
        return UInt32(truncatingIfNeeded: buffer[0])
        #else
        return nil
        #endif
    }
    #elseif canImport(Musl)
    /// h3-sdk-fix-9 (review sdk-5, S8-5): `fstatfs(descriptor)`'s `f_type`, the call made DIRECTLY. A fully static musl
    /// binary (the shipped Linux daemon, Swift's Static Linux SDK) has no dynamic loader, so the Glibc branch's lookup by
    /// name would find nothing and every lane root would read "folds". The Musl module's headers (`SwiftMusl.h`
    /// includes `<sys/statfs.h>` and `<sys/vfs.h>`) declare both `fstatfs` and `struct statfs`, so the field is read
    /// from the structure (musl: `unsigned long f_type` on every 64-bit architecture; only the low 32 bits are kept,
    /// as above). No architecture guard is needed: the layout is the header's, not one spelled here. Nil when the call
    /// fails: "folds".
    static func fileSystemType(_ descriptor: Int32) -> UInt32? {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return nil }
        return UInt32(truncatingIfNeeded: volume.f_type)
    }
    #endif
}
