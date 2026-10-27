import Foundation

// Durable crash recovery for Git operations Nucleic runs in checkouts it does not own outright
// (`docs/INCIDENT_2026-10-23_CANARY_JETSAM.md` D8). Autoship used to set the user's uncommitted
// root-checkout work aside with a bare `git stash`, and a kill before the `stash pop` left it
// hidden with nothing to restore or surface it; a kill mid-merge left `MERGE_HEAD` and wedged
// every later ship into that target.
//
// The contract here:
//   * every mutation is preceded by a durable journal write naming it (intent before effect);
//   * the stash is labelled with the operation ID, its exact OID is journaled and pinned under
//     `refs/nucleic-recovery/<op>/stash`, and it is only ever applied by that OID — never a bare
//     `pop`, which takes whatever is on top of a stash stack shared by every worktree;
//   * the stash is kept (entry and pin) until its application is proven against the expected
//     merged content; a restoration that would conflict is not attempted, and one that conflicts
//     anyway is left in place as evidence rather than reset away;
//   * recovery finishes only steps whose preconditions and outcome it can prove from the
//     repository, and stops with a `needsAttention` record when it cannot.

/// One journaled Git operation. Schema version 1; see ``GitOperationRecord/schemaVersion``.
public struct GitOperationRecord: Codable, Sendable, Equatable {
    /// Bumped on any change an older reader would misinterpret. A reader never acts on (or
    /// rewrites) a record with a higher version than it knows.
    public static let currentSchemaVersion = 1

    public enum Phase: String, Codable, Sendable, CaseIterable {
        /// Identities, refs and OIDs recorded; nothing mutated yet.
        case intent
        /// Stash label and base recorded; `git stash push` may have run.
        case stashIntent
        /// The exact stash OID is journaled and pinned.
        case stashed
        /// `git checkout <target>` may have run.
        case checkoutIntent
        case checkedOut
        /// The merge / squash / rebase+fast-forward may have run.
        case integrating
        /// The integration landed; `resultOID` is journaled.
        case integrated
        /// The session-branch resync merge may have run (in the session worktree).
        case resyncing
        case resynced
        /// A conflicted integration is being undone.
        case rollingBack
        /// The target is back at `oidBefore` (or never left it).
        case rolledBack
        /// `git stash apply <oid>` may have run; `stash.expectedTree` is journaled.
        case restoring
        /// The application is proven; dropping the entry and pin is pending.
        case restored
        /// Terminal: nothing left to do.
        case completed
        /// Terminal for the operation, but the stash is kept (entry and pin) for the user: its
        /// application would conflict, or could not be proven. Does not block later operations.
        case retained
        /// Recovery could not prove what happened. Blocks further operations on the checkouts
        /// involved until the user acknowledges it.
        case needsAttention

        public var isTerminal: Bool { self == .completed || self == .retained || self == .needsAttention }
    }

    public enum Outcome: String, Codable, Sendable {
        case clean, conflicted, notApplied, failed
    }

    /// Who ran the operation, as evidence. Live ownership itself is the record's `flock`.
    public struct Owner: Codable, Sendable, Equatable {
        public var processID: Int32
        /// Random per process: tells two lifetimes of one recycled PID apart in the evidence.
        public var processInstance: String
        public var hostName: String

        public static var current: Owner {
            Owner(
                processID: ProcessInfo.processInfo.processIdentifier,
                processInstance: GitOperationJournal.processInstance,
                hostName: localHostName())
        }

        /// `gethostname(2)`, not `ProcessInfo.hostName`, which can block on name resolution.
        private static func localHostName() -> String {
            #if os(Windows)
            return ProcessInfo.processInfo.environment["COMPUTERNAME"] ?? ""
            #else
            var buffer = [CChar](repeating: 0, count: 256)
            guard gethostname(&buffer, buffer.count - 1) == 0 else { return "" }
            return String(
                decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            #endif
        }
    }

    public struct TargetState: Codable, Sendable, Equatable {
        /// The checkout the integration lands in (the target's own worktree, or the root).
        public var checkout: GitOperationSafety.CheckoutIdentity
        public var ref: String
        public var oidBefore: String
        /// The branch the checkout was on at intent (nil when detached) and its commit.
        public var originalBranch: String?
        public var originalHeadOID: String?
    }

    public struct SourceState: Codable, Sendable, Equatable {
        public var checkout: GitOperationSafety.CheckoutIdentity
        public var branch: String
        public var oid: String
    }

    public struct StashState: Codable, Sendable, Equatable {
        /// The unique `-m` message: carries the operation ID.
        public var label: String
        /// The checkout's `HEAD` when the stash was pushed — the stash's first parent.
        public var baseOID: String
        public var oid: String?
        public var recoveryRef: String?
        /// The tree a clean application must produce at the journaled `applyHeadOID`.
        public var expectedTree: String?
        public var applyHeadOID: String?
        /// Why the stash was kept rather than applied (or why its application is unproven).
        public var retainedReason: String?
    }

    public struct ResyncState: Codable, Sendable, Equatable {
        public var headBefore: String
        public var mergedOID: String
    }

    /// What a worktree reclaim / discard did and still owes (D12). The generic ``Phase`` of a
    /// `reclaim` record is only `intent` → `integrating` → a terminal one, so an older build that
    /// decodes it never meets a phase it does not know; the detail is `step`.
    public struct ReclaimState: Codable, Sendable, Equatable {
        public enum Step: String, Codable, Sendable, CaseIterable, Comparable {
            /// Identities recorded and the pin names reserved; nothing mutated.
            case intent
            /// The branch tip is pinned under `tipRef`.
            case pinned
            /// The WIP commit may have been made (and `headRef` pinned).
            case wipIntent
            case wipCommitted
            /// `git worktree remove` / the registration prune may have run.
            case removeIntent
            case removed
            /// `git branch -D` may have run.
            case branchDeleteIntent
            case branchDeleted

            public static func < (a: Step, b: Step) -> Bool {
                allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
            }
        }

        public enum Flavor: String, Codable, Sendable {
            /// The archived-worktree sweep: keeps the work recoverable (WIP commit, pinned tip),
            /// and keeps a branch-deleting reclaim's tip pinned until it is merged or the user
            /// acknowledges it.
            case reclaim
            /// An explicit discard (or a transfer's source cleanup): the caller asked for the
            /// work to go, so the pins only cover the crash window and are released at the end.
            case discard
        }

        public var flavor: Flavor
        public var step: Step
        /// The checkout git commands ran in (the project root); recovery falls back to the
        /// record's common dir when it is gone.
        public var repoRoot: String
        public var worktreePath: String
        public var branch: String
        public var deletesBranch: Bool
        public var directoryPresent: Bool
        /// `refs/heads/<branch>` at intent (nil: no such branch), and where it is pinned.
        public var branchTip: String?
        public var tipRef: String?
        /// The worktree's HEAD once its WIP was committed (or at intent for a discard), and where
        /// it is pinned. Nil ref: it equals `branchTip`, which the tip pin already holds.
        public var headOID: String?
        public var headRef: String?
        /// `refs/heads/<branch>` after the WIP commit: what the branch deletion must find.
        public var branchTipFinal: String?
        public var wipCommitted: Bool
        /// How the removal ended ("removed", "registration pruned", "failed: …").
        public var removal: String?
        public var note: String?

        /// Every (ref, oid) this operation pins — the recovery set.
        public var pins: [(ref: String, oid: String)] {
            var out: [(ref: String, oid: String)] = []
            if let tipRef, let branchTip { out.append((ref: tipRef, oid: branchTip)) }
            if let headRef, let headOID { out.append((ref: headRef, oid: headOID)) }
            return out
        }

        /// Every commit that must survive: the pre-reclaim tip and the worktree's head.
        public var protectedOIDs: [String] {
            var out: [String] = []
            for oid in [branchTip, headOID].compactMap({ $0 }) where !out.contains(oid) { out.append(oid) }
            return out
        }
    }

    /// What an nvrsion promotion did and still owes (D9). Like ``ReclaimState`` it only ever uses
    /// the generic phases `intent` → `integrating` → a terminal one; the detail is `step`.
    ///
    /// A trunk/session promotion builds its commit in a private detached worktree
    /// (`workspacePath`, unique to this operation) cut at `baseOID`, and publishes it with a
    /// compare-and-swap onto `baseRef`; the user's checkouts are never the place work happens. A
    /// branch promotion builds on a branch of its own (`branchName`) and publishes nothing else.
    public struct PromotionState: Codable, Sendable, Equatable {
        public enum Step: String, Codable, Sendable, CaseIterable, Comparable {
            /// Identities recorded and the pin names reserved; nothing mutated.
            case intent
            /// The private worktree may have been created.
            case workspaceIntent
            case workspace
            /// The promotion commit exists and is pinned under `commitRef`.
            case committed
            /// The ref move (or the holder's fast-forward) may have run.
            case publishIntent
            case published

            public static func < (a: Step, b: Step) -> Bool {
                allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
            }
        }

        public enum Flavor: String, Codable, Sendable {
            /// `promote`: the whole trunk squashed onto `base`.
            case trunk
            /// `promoteSession`: one chat's files committed onto `base`.
            case session
            /// `promoteSessionToBranch`: one chat's files committed onto a fresh branch.
            case branch
        }

        public var flavor: Flavor
        public var step: Step
        /// The checkout git commands ran in (the project root); recovery falls back to the
        /// record's common dir when it is gone.
        public var repoRoot: String
        /// The ref the promotion publishes onto (`refs/heads/<base>`, or the branch's own ref),
        /// which also serializes promotions: one unresolved record per `baseRef`.
        public var baseRef: String
        /// `baseRef`'s commit when the promotion captured it.
        public var baseOID: String
        /// The private worktree, and whether it may exist yet is told by `step`.
        public var workspacePath: String
        /// The checkout that held `base` at intent (a promotion fast-forwards it in step with the
        /// ref), nil when no worktree held it.
        public var holderPath: String?
        /// The branch a `branch` promotion builds, and where it stood before the promotion.
        public var branchName: String?
        public var priorTip: String?
        public var priorTipRef: String?
        /// The promotion commit and the recovery ref pinning it until it is published or dropped.
        public var commitOID: String?
        public var commitRef: String?
        /// The private worktree's removal and the pins' release have begun (set before either).
        public var cleanupStarted: Bool? = nil
        public var note: String?

        /// Every (ref, oid) this operation pins.
        public var pins: [(ref: String, oid: String)] {
            var out: [(ref: String, oid: String)] = []
            if let priorTipRef, let priorTip { out.append((ref: priorTipRef, oid: priorTip)) }
            if let commitRef, let commitOID { out.append((ref: commitRef, oid: commitOID)) }
            return out
        }
    }

    public struct Attention: Codable, Sendable, Equatable {
        public var reason: String
        public var phase: Phase
    }

    public struct Stamp: Codable, Sendable, Equatable {
        public var phase: Phase
        public var at: Date
    }

    public var schemaVersion: Int
    public var operationID: String
    /// `integrate` today; D9/D12 add their own. A reconciler leaves kinds it does not know alone.
    public var kind: String
    public var createdAt: Date
    public var updatedAt: Date
    public var owner: Owner
    /// The repository's canonical common Git directory — where this record lives.
    public var commonDir: String
    public var target: TargetState
    public var source: SourceState
    public var strategy: String
    public var commitMessage: String
    public var stash: StashState?
    public var resultOID: String?
    public var resync: ResyncState?
    public var phase: Phase
    public var outcome: Outcome?
    public var attention: Attention?
    /// The user saw this record's recovery item and dismissed it; it no longer blocks.
    public var acknowledgedAt: Date?
    public var history: [Stamp]
    /// Present on `reclaim` records only (D12). Additive: a build that does not know it decodes
    /// the record, treats its kind as foreign and leaves it alone.
    public var reclaim: ReclaimState? = nil
    /// Present on `promote` records (D9).
    public var promotion: PromotionState? = nil

    public static let integrateKind = "integrate"
    public static let reclaimKind = "reclaim"
    public static let promoteKind = "promote"

    /// Whether this record holds up a new operation on `checkoutPath`.
    public func blocks(checkoutPath: String) -> Bool {
        guard acknowledgedAt == nil, phase != .completed, phase != .retained else { return false }
        return target.checkout.worktreePath == checkoutPath || source.checkout.worktreePath == checkoutPath
    }
}

/// Where a crash is simulated in tests. Production never arms one; see ``GitOperationCrashInjection``.
public enum GitOperationCheckpoint: String, Sendable, CaseIterable {
    case intent, stashCreated, stashReceipt, checkedOut, integrationApplied, squashStaged,
         resultReceipt, stashApplied, restorationReceipt, completed
    // Worktree reclaim / discard (D12): each is crossed after the effect it names and before
    // that effect's receipt is journaled, so a kill there leaves exactly that gap.
    case reclaimIntent, reclaimPinned, reclaimWIP, reclaimRemoveIntent, reclaimRemoved,
         reclaimBranchIntent, reclaimBranchDeleted, reclaimConcluded
    // Nvrsion promotion (D9), same convention.
    case promoteIntent, promotePinned, promoteWorkspace, promoteCommitBuilt, promoteCommitted,
         promotePublishIntent, promotePublished, promoteCleanup, promoteWorkspaceRemoved,
         promoteConcluded
}

/// A simulated SIGKILL: the lease releases its lock and writes nothing, exactly as process death.
public struct GitOperationSimulatedCrash: Error, Sendable, Equatable {
    public var checkpoint: GitOperationCheckpoint
}

/// Test seam: arm a crash at a checkpoint for operations in one repository (keyed by canonical
/// common dir, so parallel tests on separate repositories never see each other's arming).
public enum GitOperationCrashInjection {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var armed: [String: GitOperationCheckpoint] = [:]

    public static func arm(_ checkpoint: GitOperationCheckpoint, commonDir: String) {
        lock.lock(); defer { lock.unlock() }
        armed[GitOperationSafety.canonicalPath(commonDir)] = checkpoint
    }

    public static func disarm(commonDir: String) {
        lock.lock(); defer { lock.unlock() }
        armed[GitOperationSafety.canonicalPath(commonDir)] = nil
    }

    /// Fires once: a checkpoint that crashes disarms itself, so recovery runs unarmed.
    static func fire(_ checkpoint: GitOperationCheckpoint, commonDir: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard armed[commonDir] == checkpoint else { return false }
        armed[commonDir] = nil
        return true
    }
}

public enum GitOperationJournalError: Error, Sendable, Equatable, CustomStringConvertible {
    case repositoryUnreadable(String)
    case writeFailed(String)
    case newerSchema(operationID: String, version: Int)
    case pendingRecovery(operationIDs: [String], checkout: String)

    public var description: String {
        switch self {
        case .repositoryUnreadable(let path): return "cannot resolve the git repository at \(path)"
        case .writeFailed(let why): return "git operation journal write failed: \(why)"
        case .newerSchema(let op, let v): return "operation \(op) uses journal schema \(v), newer than this build"
        case .pendingRecovery(let ops, let checkout):
            return "interrupted git operation(s) \(ops.joined(separator: ", ")) on \(checkout) need recovery first"
        }
    }
}

/// The journal of one repository: `<common dir>/nucleic-operations/<op>.json`, with a sibling
/// `<op>.lock` whose `flock` marks the live owner. Kept beside the refs it describes, so it is
/// found from the repository alone (no app database, no session hydration) and goes away with it.
public struct GitOperationJournal: Sendable {
    public let commonDir: String
    public var directory: String { (commonDir as NSString).appendingPathComponent("nucleic-operations") }

    /// Per-process identity recorded as the owner of each operation this process begins.
    static let processInstance = UUID().uuidString.lowercased()

    public init(commonDir: String) {
        self.commonDir = GitOperationSafety.canonicalPath(commonDir)
    }

    /// The journal of the repository containing `path` (any of its checkouts).
    public static func forRepository(at path: String, git: GitRunner) async throws -> GitOperationJournal {
        guard let identity = await GitOperationSafety.identity(of: path, git: git) else {
            throw GitOperationJournalError.repositoryUnreadable(path)
        }
        return GitOperationJournal(commonDir: identity.commonDir)
    }

    public enum Entry: Sendable {
        case record(GitOperationRecord)
        /// A journal file that does not decode, or uses a newer schema. Never acted on.
        case unreadable(path: String, reason: String)
    }

    /// Every journal entry, oldest first. A missing directory is an empty journal; an unreadable
    /// directory throws (fail closed: the caller must not conclude there is nothing pending).
    public func entries() throws -> [Entry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory) else { return [] }
        let names = try fm.contentsOfDirectory(atPath: directory)
            .filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
            .sorted()
        var out: [(Date, Entry)] = []
        for name in names {
            let path = (directory as NSString).appendingPathComponent(name)
            do {
                let record = try Self.decode(Data(contentsOf: URL(fileURLWithPath: path)))
                guard record.schemaVersion <= GitOperationRecord.currentSchemaVersion else {
                    out.append((.distantPast, .unreadable(
                        path: path, reason: "schema \(record.schemaVersion) is newer than this build")))
                    continue
                }
                out.append((record.createdAt, .record(record)))
            } catch {
                out.append((.distantPast, .unreadable(path: path, reason: "\(error)")))
            }
        }
        return out.sorted { $0.0 < $1.0 }.map(\.1)
    }

    /// Persist `record` durably and take its lock, before the caller mutates anything.
    public func begin(_ record: GitOperationRecord) throws -> GitOperationLease {
        try FileManager.default.createDirectory(
            atPath: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        guard let lock = GitOperationFileLock.acquire(at: lockPath(record.operationID)) else {
            throw GitOperationJournalError.writeFailed("operation ID \(record.operationID) is already locked")
        }
        let lease = GitOperationLease(journal: self, record: record, lock: lock)
        try lease.persist()
        return lease
    }

    /// Take ownership of an existing record for recovery. Nil when a live process holds it.
    public func claim(_ operationID: String) throws -> GitOperationLease? {
        guard let lock = GitOperationFileLock.acquire(at: lockPath(operationID)) else { return nil }
        // Re-read under the lock: the owner may have finished between listing and locking.
        let path = recordPath(operationID)
        guard FileManager.default.fileExists(atPath: path) else {
            lock.release(removingFile: true)
            return nil
        }
        let record: GitOperationRecord
        do {
            record = try Self.decode(Data(contentsOf: URL(fileURLWithPath: path)))
        } catch {
            lock.release(removingFile: false)
            throw error
        }
        guard record.schemaVersion <= GitOperationRecord.currentSchemaVersion else {
            lock.release(removingFile: false)
            throw GitOperationJournalError.newerSchema(
                operationID: operationID, version: record.schemaVersion)
        }
        return GitOperationLease(journal: self, record: record, lock: lock)
    }

    func recordPath(_ operationID: String) -> String {
        (directory as NSString).appendingPathComponent("\(operationID).json")
    }

    func lockPath(_ operationID: String) -> String {
        (directory as NSString).appendingPathComponent("\(operationID).lock")
    }

    public static func newOperationID() -> String { "gop-" + UUID().uuidString.lowercased() }

    public static func recoveryRef(_ operationID: String) -> String {
        "refs/nucleic-recovery/\(operationID)/stash"
    }

    /// `refs/nucleic-recovery/<op>/<name>`: where a reclaim pins its `tip` and `head`.
    public static func recoveryRef(_ operationID: String, _ name: String) -> String {
        "refs/nucleic-recovery/\(operationID)/\(name)"
    }

    static func encode(_ record: GitOperationRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(record)
    }

    static func decode(_ data: Data) throws -> GitOperationRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(GitOperationRecord.self, from: data)
    }
}

/// Exclusive ownership of one journaled operation for as long as it lives. Every `update`
/// persists before returning, so a caller that proceeds to a mutation after it knows the intent
/// is on disk.
public final class GitOperationLease: @unchecked Sendable {
    public let journal: GitOperationJournal
    private let lock = NSLock()
    private var current: GitOperationRecord
    private var fileLock: GitOperationFileLock?

    init(journal: GitOperationJournal, record: GitOperationRecord, lock: GitOperationFileLock) {
        self.journal = journal
        self.current = record
        self.fileLock = lock
    }

    deinit { fileLock?.release(removingFile: false) }

    public var record: GitOperationRecord {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    /// Still owned: not yet finished or abandoned.
    public var isHeld: Bool {
        lock.lock(); defer { lock.unlock() }
        return fileLock != nil
    }

    /// Mutate and durably persist the record. A phase change is stamped into `history`.
    public func update(_ change: (inout GitOperationRecord) -> Void) throws {
        lock.lock()
        let before = current.phase
        var next = current
        change(&next)
        next.updatedAt = Date()
        if next.phase != before {
            next.history.append(.init(phase: next.phase, at: next.updatedAt))
            if next.history.count > 64 { next.history.removeFirst(next.history.count - 64) }
        }
        let previous = current
        current = next
        lock.unlock()
        do {
            try persist()
        } catch {
            lock.lock(); current = previous; lock.unlock()
            throw error
        }
    }

    public func advance(to phase: GitOperationRecord.Phase) throws {
        try update { $0.phase = phase }
    }

    /// Crash-test seam. Throws ``GitOperationSimulatedCrash`` when armed for this repository.
    public func checkpoint(_ checkpoint: GitOperationCheckpoint) throws {
        if GitOperationCrashInjection.fire(checkpoint, commonDir: journal.commonDir) {
            throw GitOperationSimulatedCrash(checkpoint: checkpoint)
        }
    }

    /// Release ownership as process death would: no write, the lock simply goes away.
    public func abandon() {
        lock.lock(); let held = fileLock; fileLock = nil; lock.unlock()
        held?.release(removingFile: false)
    }

    /// Release ownership after the record reached a terminal phase. A completed record is
    /// removed (journal file and lock); a retained or needs-attention one stays as evidence.
    public func finish() {
        let record = self.record
        if record.phase == .completed {
            try? FileManager.default.removeItem(atPath: journal.recordPath(record.operationID))
        }
        lock.lock(); let held = fileLock; fileLock = nil; lock.unlock()
        held?.release(removingFile: record.phase == .completed)
    }

    func persist() throws {
        let record = self.record
        let data: Data
        do { data = try GitOperationJournal.encode(record) } catch {
            throw GitOperationJournalError.writeFailed("encode: \(error)")
        }
        try GitOperationDurableWrite.write(data, to: journal.recordPath(record.operationID))
    }
}

/// `flock(2)` on a lock file: released by the kernel when the process dies, so a lock that can
/// be taken proves its previous owner is gone — no PID-reuse guesswork.
final class GitOperationFileLock: @unchecked Sendable {
    private let path: String
    private var fd: Int32

    private init(path: String, fd: Int32) {
        self.path = path
        self.fd = fd
    }

    static func acquire(at path: String) -> GitOperationFileLock? {
        #if os(Windows)
        return GitOperationFileLock(path: path, fd: -1)
        #else
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        // A child forked by a concurrent spawn holds every descriptor until it execs
        // (`O_CLOEXEC` applies at exec), so a lock can look held for that instant after its
        // owner let go. Retry briefly before concluding a live owner exists.
        var attempts = 10
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            attempts -= 1
            guard code == EWOULDBLOCK, attempts > 0 else {
                close(fd)
                return nil
            }
            usleep(20_000)
        }
        return GitOperationFileLock(path: path, fd: fd)
        #endif
    }

    func release(removingFile: Bool) {
        guard fd != -2 else { return }
        #if !os(Windows)
        if removingFile { unlink(path) }
        if fd >= 0 { close(fd) }
        #endif
        fd = -2
    }

    deinit { release(removingFile: false) }
}

/// Checked atomic replacement for journal files: exclusive temp in the destination directory,
/// complete write, fsync, rename, fsync of the directory. An error before the rename leaves the
/// previous record intact.
enum GitOperationDurableWrite {
    static func write(_ data: Data, to path: String) throws {
        #if os(Windows)
        do { try data.write(to: URL(fileURLWithPath: path), options: .atomic) } catch {
            throw GitOperationJournalError.writeFailed("\(error)")
        }
        #else
        let directory = (path as NSString).deletingLastPathComponent
        let temp = (directory as NSString).appendingPathComponent(".tmp-\(UUID().uuidString)")
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure("open temp", errno) }
        var written = 0
        let writeError: Int32? = data.withUnsafeBytes { raw -> Int32? in
            guard let base = raw.baseAddress else { return nil }
            while written < raw.count {
                let n = Foundation.write(fd, base + written, raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return errno
                }
                written += n
            }
            return nil
        }
        if let writeError {
            close(fd); unlink(temp)
            throw failure("write", writeError)
        }
        if fsync(fd) != 0 {
            let code = errno
            close(fd); unlink(temp)
            throw failure("fsync", code)
        }
        if close(fd) != 0 {
            let code = errno
            unlink(temp)
            throw failure("close", code)
        }
        if rename(temp, path) != 0 {
            let code = errno
            unlink(temp)
            throw failure("rename", code)
        }
        // Published; the directory sync makes the rename itself durable.
        let dirFD = open(directory, O_RDONLY | O_CLOEXEC)
        guard dirFD >= 0 else { throw failure("open directory", errno) }
        defer { close(dirFD) }
        if fsync(dirFD) != 0 { throw failure("fsync directory", errno) }
        #endif
    }

    private static func failure(_ step: String, _ code: Int32) -> GitOperationJournalError {
        .writeFailed("\(step): \(String(cString: strerror(code)))")
    }
}

// MARK: - Stash ledger

/// Exact-OID stash handling. The stash stack (`refs/stash` and its reflog) is shared by every
/// checkout of a repository, so positions shift under concurrent pushes; only OIDs and the
/// operation's unique label identify an entry.
public struct GitStashLedger: Sendable {
    public struct Entry: Sendable, Equatable {
        public var index: Int
        public var oid: String
        public var subject: String
    }

    let git: GitRunner

    public init(git: GitRunner) { self.git = git }

    /// The stash stack, top first. Throws when it cannot be read (an absent stack is empty).
    public func entries(in cwd: String) async throws -> [Entry] {
        let exists = try await git.run(["rev-parse", "--verify", "--quiet", "refs/stash"], in: cwd)
        guard exists.ok else { return [] }
        let out = try await git.checked(["log", "-g", "--format=%H%x09%gs", "refs/stash"], in: cwd)
        return out.split(separator: "\n").enumerated().compactMap { index, line in
            let parts = line.split(separator: "\t", maxSplits: 1)
            guard let oid = parts.first else { return nil }
            return Entry(index: index, oid: String(oid), subject: parts.count > 1 ? String(parts[1]) : "")
        }
    }

    public func entries(labelled label: String, in cwd: String) async throws -> [Entry] {
        try await entries(in: cwd).filter { $0.subject.hasSuffix(label) }
    }

    public func contains(_ oid: String, in cwd: String) async throws -> Bool {
        try await entries(in: cwd).contains { $0.oid == oid }
    }

    /// Pin `oid` under `ref` so neither a user `stash drop`/`clear` nor gc can lose it.
    public func pin(_ oid: String, as ref: String, in cwd: String) async throws {
        let existing = try await git.run(["rev-parse", "--verify", "--quiet", ref], in: cwd)
        if existing.ok {
            let current = existing.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard current == oid else {
                throw GitError.commandFailed(
                    command: "git update-ref \(ref)", status: 1,
                    stderr: "recovery ref already points at \(current)")
            }
            return
        }
        try await git.checked(["update-ref", "-m", "nucleic recovery pin", ref, oid, ""], in: cwd)
    }

    public func unpin(_ ref: String, expecting oid: String, in cwd: String) async throws {
        let existing = try await git.run(["rev-parse", "--verify", "--quiet", ref], in: cwd)
        guard existing.ok else { return }
        try await git.checked(["update-ref", "-d", ref, oid], in: cwd)
    }

    /// Drop exactly the entry holding `oid`. `git stash drop` reports the OID it removed; if a
    /// concurrent push shifted the stack and a different entry went, it is stored back.
    public func drop(_ oid: String, in cwd: String) async throws {
        for _ in 0..<4 {
            guard let entry = try await entries(in: cwd).first(where: { $0.oid == oid }) else { return }
            let result = try await git.run(["stash", "drop", "stash@{\(entry.index)}"], in: cwd)
            guard result.ok else {
                throw GitError.commandFailed(
                    command: "git stash drop stash@{\(entry.index)}", status: result.status,
                    stderr: result.stderr)
            }
            // A concurrent push shifted the stack: put back what went, then look again.
            if let dropped = Self.droppedOID(result.stdout + result.stderr), !oid.hasPrefix(dropped) {
                let full = try await git.checked(["rev-parse", "--verify", "\(dropped)^{commit}"], in: cwd)
                let message = try await git.checked(["log", "-1", "--format=%s", full], in: cwd)
                try await git.checked(["stash", "store", "-m", message, full], in: cwd)
            }
        }
        throw GitError.commandFailed(
            command: "git stash drop \(oid)", status: 1, stderr: "stash stack kept moving")
    }

    /// `Dropped refs/stash@{0} (<oid>)` → `<oid>`.
    static func droppedOID(_ output: String) -> String? {
        guard let open = output.lastIndex(of: "("), let close = output.lastIndex(of: ")"),
            open < close
        else { return nil }
        let oid = output[output.index(after: open)..<close]
        return oid.allSatisfy(\.isHexDigit) && !oid.isEmpty ? String(oid) : nil
    }

    public enum Prediction: Sendable, Equatable {
        /// Applying produces exactly this tree (relative to `HEAD`) with no conflict.
        case clean(tree: String)
        case conflicts([String])
        /// Untracked files in the stash already exist in the checkout.
        case untrackedCollision([String])
        /// This git cannot predict it (no `merge-tree --write-tree`).
        case unknown(String)
    }

    /// What `git stash apply <oid>` would do to the clean checkout at `cwd`, computed without
    /// touching it: a three-way merge of the stash onto `HEAD` from the stash's own base — the
    /// merge `stash apply` performs — plus a collision check for its untracked files.
    public func predictApplication(of oid: String, in cwd: String) async throws -> Prediction {
        let untracked = try await untrackedPaths(of: oid, in: cwd)
        let collisions = untracked.filter {
            FileManager.default.fileExists(atPath: (cwd as NSString).appendingPathComponent($0))
        }
        if !collisions.isEmpty { return .untrackedCollision(collisions) }
        var result = try await git.run(
            ["merge-tree", "--write-tree", "--name-only", "--no-messages",
             "--merge-base=\(oid)^1", "HEAD", oid], in: cwd)
        if result.status > 1 {
            // Before git 2.40 `--merge-base` is unknown; without it merge-tree picks the merge
            // base itself, which equals the stash base only when HEAD descends from it.
            let ancestor = try await git.run(
                ["merge-base", "--is-ancestor", "\(oid)^1", "HEAD"], in: cwd)
            guard ancestor.ok else {
                return .unknown("merge-tree --merge-base unsupported and HEAD does not descend from the stash base")
            }
            result = try await git.run(
                ["merge-tree", "--write-tree", "--name-only", "--no-messages", "HEAD", oid], in: cwd)
        }
        let lines = result.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        switch result.status {
        case 0:
            guard let tree = lines.first, !tree.isEmpty else { return .unknown("merge-tree printed no tree") }
            return .clean(tree: tree)
        case 1:
            return .conflicts(Array(lines.dropFirst().prefix { !$0.isEmpty }))
        default:
            return .unknown("merge-tree exited \(result.status): \(result.stderr.prefix(200))")
        }
    }

    /// Paths stored in the stash's untracked-files commit (`<oid>^3`), if it has one.
    public func untrackedPaths(of oid: String, in cwd: String) async throws -> [String] {
        let third = try await git.run(["rev-parse", "--verify", "--quiet", "\(oid)^3"], in: cwd)
        guard third.ok else { return [] }
        let out = try await git.checked(["ls-tree", "-r", "-z", "--name-only", "\(oid)^3"], in: cwd)
        return out.split(separator: "\0").map(String.init)
    }

    /// Whether the checkout's working files equal what applying the stash onto the journaled head
    /// produces: every tracked path the stash changed matches `expectedTree`, every untracked
    /// file it stored matches its blob. Nil when it cannot be decided (a symlink, an unreadable
    /// file); false on any mismatch.
    public func applicationIsProven(
        of oid: String, expectedTree: String, in cwd: String
    ) async throws -> Bool? {
        let tracked = try await git.checked(
            ["diff", "--name-only", "-z", "--no-renames", "\(oid)^1", oid], in: cwd)
            .split(separator: "\0").map(String.init)
        var expectations: [(path: String, treeish: String)] = tracked.map { ($0, expectedTree) }
        expectations += try await untrackedPaths(of: oid, in: cwd).map { ($0, "\(oid)^3") }
        for (path, treeish) in expectations {
            let listing = try await git.checked(["ls-tree", "-z", treeish, "--", path], in: cwd)
            let full = (cwd as NSString).appendingPathComponent(path)
            var isDirectory: ObjCBool = false
            let present = FileManager.default.fileExists(atPath: full, isDirectory: &isDirectory)
            guard !listing.isEmpty else {
                if present && !isDirectory.boolValue { return false }
                continue
            }
            // `<mode> <type> <oid>\t<path>`
            let fields = listing.split(separator: "\t", maxSplits: 1)[0].split(separator: " ")
            guard fields.count == 3 else { return nil }
            if fields[0] == "120000" || fields[1] != "blob" { return nil }
            guard present, !isDirectory.boolValue else { return false }
            let actual = try await git.run(["hash-object", "--", path], in: cwd)
            guard actual.ok else { return nil }
            if actual.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != String(fields[2]) {
                return false
            }
        }
        return true
    }
}

// MARK: - Reconciler

/// Drives a journaled operation to a terminal phase using only what the repository proves.
/// Shared by the integration's own error path, the pre-flight of the next integration, and
/// launch recovery — so a kill anywhere is finished by the same code that would have finished it.
public struct GitOperationReconciler: Sendable {
    public enum Settlement: Sendable {
        case completed(GitOperationRecord)
        case retained(GitOperationRecord)
        case needsAttention(GitOperationRecord)
        /// A transient failure (git timed out, a write failed): left at its phase for a retry.
        case deferred(GitOperationRecord, String)
        /// A live process holds it (the record as last listed).
        case ownedElsewhere(GitOperationRecord)
        /// A kind this reconciler does not handle (D9/D12 records); untouched.
        case foreign(GitOperationRecord)
        case unreadable(path: String, reason: String)

        public var record: GitOperationRecord? {
            switch self {
            case .completed(let r), .retained(let r), .needsAttention(let r), .deferred(let r, _),
                 .foreign(let r), .ownedElsewhere(let r): return r
            case .unreadable: return nil
            }
        }
    }

    let git: GitRunner
    var stashes: GitStashLedger { GitStashLedger(git: git) }

    public init(git: GitRunner) { self.git = git }

    /// Settle every unowned, unfinished record in `journal`. Terminal records are reported as
    /// they are (a retained stash whose pin the user removed is cleared).
    public func reconcileAll(in journal: GitOperationJournal) async -> [Settlement] {
        let entries: [GitOperationJournal.Entry]
        do { entries = try journal.entries() } catch {
            return [.unreadable(path: journal.directory, reason: "\(error)")]
        }
        var out: [Settlement] = []
        for entry in entries {
            switch entry {
            case .unreadable(let path, let reason):
                out.append(.unreadable(path: path, reason: reason))
            case .record(let listed):
                let lease: GitOperationLease?
                do { lease = try journal.claim(listed.operationID) } catch {
                    out.append(.unreadable(
                        path: journal.recordPath(listed.operationID), reason: "\(error)"))
                    continue
                }
                guard let lease else {
                    // Gone (finished meanwhile) or held by a live owner.
                    if FileManager.default.fileExists(atPath: journal.recordPath(listed.operationID)) {
                        out.append(.ownedElsewhere(listed))
                    }
                    continue
                }
                do {
                    out.append(try await settle(lease))
                } catch {
                    // Only a simulated crash escapes `settle`; it already abandoned the lease.
                    out.append(.deferred(lease.record, "\(error)"))
                }
            }
        }
        return out
    }

    /// Drive one owned record as far as proof allows, then release it. Throws only
    /// ``GitOperationSimulatedCrash`` (after abandoning the lease, as death would).
    public func settle(_ lease: GitOperationLease) async throws -> Settlement {
        guard lease.isHeld else { return .deferred(lease.record, "lease already released") }
        guard lease.record.kind == GitOperationRecord.integrateKind else {
            lease.abandon()
            return .foreign(lease.record)
        }
        if lease.record.phase == .retained {
            await clearRetainedIfUserResolved(lease)
        }
        do {
            var steps = 0
            while !lease.record.phase.isTerminal {
                steps += 1
                guard steps <= 32 else {
                    try attention(lease, "recovery did not converge")
                    break
                }
                try await step(lease)
            }
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            let record = lease.record
            lease.abandon()
            return .deferred(record, "\(error)")
        }
        let record = lease.record
        lease.finish()
        switch record.phase {
        case .completed: return .completed(record)
        case .retained: return .retained(record)
        default: return .needsAttention(record)
        }
    }

    private func step(_ lease: GitOperationLease) async throws {
        let record = lease.record
        let mergeDir = record.target.checkout.worktreePath
        switch record.phase {
        case .intent:
            // Nothing was mutated after the intent: no stash intent, no checkout intent.
            try lease.update { $0.phase = .completed; $0.outcome = $0.outcome ?? .notApplied }

        case .stashIntent:
            try await reconcileStashCreation(lease)

        case .stashed, .checkoutIntent, .checkedOut:
            // The integration never started. The checkout may have switched onto the target
            // (exactly what the integration does too); anything else is someone else's change.
            let probe = await GitOperationSafety.probe(mergeDir, git: git)
            let allowed = Set([record.target.oidBefore, record.target.originalHeadOID].compactMap { $0 })
            guard probe.isSettled, let head = probe.headOID, allowed.contains(head) else {
                try attention(lease, "the target checkout changed before the integration started"
                    + Self.describe(probe))
                return
            }
            guard probe.isClean || record.stash?.oid == nil else {
                // Changes the stash did not take (or that arrived since): applying over them would
                // mix the two. The stash stays, entry and pin, for the user.
                try lease.update {
                    $0.stash?.retainedReason = "the checkout has uncommitted changes the stash does not hold"
                    $0.phase = .retained
                    $0.outcome = .notApplied
                }
                return
            }
            try lease.update { $0.phase = .rolledBack; $0.outcome = .notApplied }

        case .integrating, .rollingBack:
            try await reconcileIntegration(lease)

        case .integrated, .resynced, .rolledBack:
            if let stash = record.stash, stash.oid != nil {
                try await restoreStash(lease)
            } else {
                try lease.advance(to: .completed)
            }

        case .restoring:
            try await reconcileRestoration(lease, justApplied: false)

        case .restored:
            try await releaseStash(lease)

        case .resyncing:
            try await reconcileResync(lease)

        case .completed, .retained, .needsAttention:
            break
        }
    }

    // MARK: stash creation

    /// A kill between `stash push` and its receipt: find the stash by its unique label, prove it
    /// is ours by ancestry, then journal and pin it. Ambiguity stops recovery.
    private func reconcileStashCreation(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let stash = record.stash else {
            try attention(lease, "stash intent without a stash record")
            return
        }
        let mergeDir = record.target.checkout.worktreePath
        let labelled = try await stashes.entries(labelled: stash.label, in: mergeDir)
        let probe = await GitOperationSafety.probe(mergeDir, git: git)
        switch labelled.count {
        case 0:
            // `stash push` never published a stash. Its dirt must still be in the tree; a tree
            // that is clean with no stash to show for it is not something to guess about.
            guard probe.isSettled, !probe.isClean else {
                try attention(lease, "stash intent recorded but no labelled stash exists and the tree is clean")
                return
            }
            try lease.update { $0.stash = nil; $0.phase = .completed; $0.outcome = .notApplied }
        case 1:
            let oid = labelled[0].oid
            let parent = try await git.run(["rev-parse", "--verify", "\(oid)^1"], in: mergeDir)
            guard parent.ok,
                parent.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == stash.baseOID
            else {
                try attention(lease, "the labelled stash \(oid) does not descend from the journaled base")
                return
            }
            let ref = GitOperationJournal.recoveryRef(record.operationID)
            try await stashes.pin(oid, as: ref, in: mergeDir)
            try lease.update { $0.stash?.oid = oid; $0.stash?.recoveryRef = ref }
            if probe.isSettled, probe.isClean {
                try lease.advance(to: .stashed)
            } else {
                // `stash push` stores before it cleans the tree: the changes may be in both
                // places. Applying would duplicate them, so keep the stash and stop there.
                try lease.update {
                    $0.stash?.retainedReason = "the checkout still holds uncommitted changes; the stash may duplicate them"
                    $0.phase = .retained
                    $0.outcome = .notApplied
                }
            }
        default:
            try attention(lease, "\(labelled.count) stashes carry this operation's label")
        }
    }

    // MARK: integration

    private func reconcileIntegration(_ lease: GitOperationLease) async throws {
        let record = lease.record
        let mergeDir = record.target.checkout.worktreePath
        let before = record.target.oidBefore
        var probe = await GitOperationSafety.probe(mergeDir, git: git)
        guard probe.identity != nil, let head = probe.headOID else {
            try attention(lease, "the target checkout is unreadable" + Self.describe(probe))
            return
        }

        if record.strategy == "rebase" {
            let source = record.source.checkout.worktreePath
            let sourceProbe = await GitOperationSafety.probe(source, git: git)
            if sourceProbe.blockers.contains(.operationInProgress("rebase")) {
                guard let gitDir = sourceProbe.identity?.gitDir,
                    Self.rebaseOrigHead(gitDir: gitDir) == record.source.oid
                else {
                    try attention(lease, "a rebase in the source worktree is not the journaled one")
                    return
                }
                try await git.checked(["rebase", "--abort"], in: source)
                let tip = try await git.checked(["rev-parse", "--verify", "\(record.source.branch)^{commit}"], in: source)
                guard tip == record.source.oid else {
                    try attention(lease, "the source branch did not return to its journaled tip")
                    return
                }
            } else if !sourceProbe.isSettled {
                try attention(lease, "the source worktree is not settled" + Self.describe(sourceProbe))
                return
            }
        }

        // Undo a stopped merge or a staged/conflicted squash that is provably this operation's.
        if head == before, probe.mergeHead != nil || probe.blockers.contains(.squashPending)
            || probe.blockers.contains(where: { if case .unmergedEntries = $0 { return true }; return false }) {
            let gitDir = probe.identity!.gitDir
            switch record.strategy {
            case "merge":
                guard probe.mergeHead == record.source.oid else {
                    try attention(lease, "MERGE_HEAD is not the journaled source commit")
                    return
                }
                try await git.checked(["merge", "--abort"], in: mergeDir)
            case "squash":
                // `--squash` sets no MERGE_HEAD; the journal plus SQUASH_MSG naming the source
                // commit is the proof. The tree was clean before (dirt was stashed), so
                // `reset --merge` undoes exactly what the squash staged and refuses otherwise.
                let message = (try? String(
                    contentsOfFile: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"),
                    encoding: .utf8)) ?? ""
                guard probe.mergeHead == nil, message.contains(record.source.oid) else {
                    try attention(lease, "the staged squash is not provably the journaled one")
                    return
                }
                try await git.checked(["reset", "--merge", "HEAD"], in: mergeDir)
                try? FileManager.default.removeItem(
                    atPath: (gitDir as NSString).appendingPathComponent("SQUASH_MSG"))
            default:
                try attention(lease, "unexpected merge state for a \(record.strategy) integration")
                return
            }
            probe = await GitOperationSafety.probe(mergeDir, git: git)
            guard probe.isSettled, probe.isClean, probe.headOID == before else {
                try attention(lease, "rolling back the interrupted integration left the target unsettled"
                    + Self.describe(probe))
                return
            }
            try lease.update {
                $0.phase = .rolledBack
                if $0.outcome == nil { $0.outcome = .notApplied }
            }
            return
        }

        guard probe.isSettled, probe.isClean else {
            try attention(lease, "the target checkout is not settled" + Self.describe(probe))
            return
        }
        if head == before {
            // Nothing landed (or a no-op squash): nothing to undo.
            try lease.update {
                $0.phase = .rolledBack
                if $0.outcome == nil { $0.outcome = .notApplied }
            }
            return
        }
        if try await landed(record, head: head, in: mergeDir) {
            try lease.update {
                $0.resultOID = head
                $0.phase = .integrated
                $0.outcome = .clean
            }
            return
        }
        try attention(lease, "the target moved to \(head), which is not this integration's result")
    }

    /// Whether `head` is provably the commit this integration produces.
    private func landed(_ record: GitOperationRecord, head: String, in cwd: String) async throws -> Bool {
        let before = record.target.oidBefore
        let parents = try await git.checked(["rev-list", "--parents", "-n", "1", head], in: cwd)
            .split(separator: " ").dropFirst().map(String.init)
        switch record.strategy {
        case "merge":
            return parents == [before, record.source.oid]
        case "squash":
            guard parents == [before] else { return false }
            let message = try await git.checked(["log", "-1", "--format=%B", head], in: cwd)
            guard message == record.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            else { return false }
            let merged = try await git.run(
                ["merge-tree", "--write-tree", "--no-messages", before, record.source.oid], in: cwd)
            let tree = try await git.checked(["rev-parse", "\(head)^{tree}"], in: cwd)
            return merged.ok
                && merged.stdout.split(separator: "\n").first.map(String.init) == tree
        case "rebase":
            let tip = try await git.checked(
                ["rev-parse", "--verify", "\(record.source.branch)^{commit}"], in: cwd)
            let descends = try await git.run(["merge-base", "--is-ancestor", before, head], in: cwd)
            return tip == head && descends.ok
        default:
            return false
        }
    }

    static func rebaseOrigHead(gitDir: String) -> String? {
        for dir in ["rebase-merge", "rebase-apply"] {
            let path = ((gitDir as NSString).appendingPathComponent(dir) as NSString)
                .appendingPathComponent("orig-head")
            if let raw = try? String(contentsOfFile: path, encoding: .utf8) {
                return raw.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }

    // MARK: restoration

    /// Apply the journaled stash by exact OID onto the settled, clean target — only when the
    /// application is predicted clean — and prove the result before letting the stash go.
    /// Shared by the integration's normal path and recovery.
    public func restoreStash(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let stash = record.stash, let oid = stash.oid else {
            try lease.advance(to: .completed)
            return
        }
        let mergeDir = record.target.checkout.worktreePath
        let probe = await GitOperationSafety.probe(mergeDir, git: git)
        guard probe.isSettled, let head = probe.headOID else {
            try attention(lease, "the target checkout is not settled for restoration" + Self.describe(probe))
            return
        }
        let expectedHead = record.resultOID ?? record.target.oidBefore
        guard head == expectedHead || (record.resultOID == nil && head == record.target.originalHeadOID)
        else {
            try retain(lease, "the target moved to \(head) before the stash could be restored")
            return
        }
        guard probe.isClean else {
            try retain(lease, "the target checkout gained changes during the integration")
            return
        }
        // Applied by OID, so a pinned commit the user dropped from the stack still restores.
        let exists = try await git.run(["cat-file", "-e", "\(oid)^{commit}"], in: mergeDir)
        guard exists.ok else {
            try attention(lease, "the journaled stash \(oid) no longer exists")
            return
        }
        switch try await stashes.predictApplication(of: oid, in: mergeDir) {
        case .clean(let tree):
            try lease.update {
                $0.stash?.expectedTree = tree
                $0.stash?.applyHeadOID = head
                $0.phase = .restoring
            }
            try lease.checkpoint(.restorationReceipt)
            _ = try await git.run(["stash", "apply", oid], in: mergeDir)
            try lease.checkpoint(.stashApplied)
            try await reconcileRestoration(lease, justApplied: true)
        case .conflicts(let paths):
            try retain(lease, "restoring it would conflict with the integration in "
                + paths.prefix(5).joined(separator: ", "))
        case .untrackedCollision(let paths):
            try retain(lease, "its untracked files collide with "
                + paths.prefix(5).joined(separator: ", "))
        case .unknown(let why):
            try retain(lease, "its application could not be predicted (\(why))")
        }
    }

    /// The stash apply may have run. Clean tree → it did not; matching tree → it did, proven;
    /// conflicted → leave the evidence; anything else → ask. Never applies twice.
    private func reconcileRestoration(_ lease: GitOperationLease, justApplied: Bool) async throws {
        let record = lease.record
        guard let stash = record.stash, let oid = stash.oid, let tree = stash.expectedTree else {
            try attention(lease, "restoration recorded without a stash receipt")
            return
        }
        let mergeDir = record.target.checkout.worktreePath
        let probe = await GitOperationSafety.probe(mergeDir, git: git)
        guard probe.headOID == stash.applyHeadOID else {
            try attention(lease, "the target moved during restoration" + Self.describe(probe))
            return
        }
        if probe.blockers.contains(where: { if case .unmergedEntries = $0 { return true }; return false }) {
            try attention(lease, "the stash restoration conflicted; the checkout and stash \(oid) are left as evidence")
            return
        }
        guard probe.isSettled else {
            try attention(lease, "the target is not settled after restoration" + Self.describe(probe))
            return
        }
        if probe.isClean {
            // The apply never ran, or refused before touching anything. Straight after our own
            // apply that is a refusal: keep the stash. After a kill, apply it now (once).
            guard !justApplied else {
                try retain(lease, "git stash apply changed nothing")
                return
            }
            try lease.advance(to: record.resultOID == nil ? .rolledBack : .integrated)
            try await restoreStash(lease)
            return
        }
        switch try await stashes.applicationIsProven(of: oid, expectedTree: tree, in: mergeDir) {
        case true?:
            try lease.advance(to: .restored)
            try await releaseStash(lease)
        case false?:
            try attention(lease, "the checkout's changes do not match the stash application; stash \(oid) is kept")
        case nil:
            try lease.update {
                $0.stash?.retainedReason = "applied, but the result could not be verified; the stash is kept as a backup"
                $0.phase = .retained
            }
        }
    }

    /// Restoration is proven: drop exactly this entry and the pin.
    private func releaseStash(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let stash = record.stash, let oid = stash.oid else {
            try lease.advance(to: .completed)
            return
        }
        let mergeDir = record.target.checkout.worktreePath
        try await stashes.drop(oid, in: mergeDir)
        if let ref = stash.recoveryRef {
            try await stashes.unpin(ref, expecting: oid, in: mergeDir)
        }
        try lease.advance(to: .completed)
        try lease.checkpoint(.completed)
    }

    // MARK: resync

    /// A kill during the session-branch resync: abort a stopped merge that is provably the
    /// resync's; a finished or never-started one needs nothing.
    private func reconcileResync(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let resync = record.resync else {
            try lease.advance(to: .resynced)
            return
        }
        let source = record.source.checkout.worktreePath
        let probe = await GitOperationSafety.probe(source, git: git)
        if probe.mergeHead != nil {
            guard probe.mergeHead == resync.mergedOID, probe.headOID == resync.headBefore else {
                try attention(lease, "a merge in the session worktree is not the journaled resync")
                return
            }
            try await git.checked(["merge", "--abort"], in: source)
        }
        try lease.advance(to: .resynced)
    }

    /// Clear a retained record whose stash the user has already dealt with (pin and entry gone).
    private func clearRetainedIfUserResolved(_ lease: GitOperationLease) async {
        let record = lease.record
        guard let stash = record.stash, let oid = stash.oid, let ref = stash.recoveryRef else { return }
        let mergeDir = record.target.checkout.worktreePath
        guard let pinned = try? await git.run(["rev-parse", "--verify", "--quiet", ref], in: mergeDir),
            !pinned.ok,
            let listed = try? await stashes.contains(oid, in: mergeDir), !listed
        else { return }
        try? lease.advance(to: .completed)
    }

    // MARK: helpers

    private func attention(_ lease: GitOperationLease, _ reason: String) throws {
        try lease.update {
            $0.attention = .init(reason: reason, phase: $0.phase)
            $0.phase = .needsAttention
        }
    }

    private func retain(_ lease: GitOperationLease, _ reason: String) throws {
        try lease.update {
            $0.stash?.retainedReason = reason
            $0.phase = .retained
        }
    }

    static func describe(_ probe: GitOperationSafety.Probe) -> String {
        var parts = probe.blockers.map(\.description)
        if probe.blockers.isEmpty, !probe.isClean { parts.append("uncommitted changes present") }
        return parts.isEmpty ? "" : " (" + parts.joined(separator: "; ") + ")"
    }
}

// MARK: - Worktree reclaim (D12)

/// Why a reclaim or discard stopped before (or instead of) destroying anything.
public enum GitReclaimError: Error, Sendable, Equatable, CustomStringConvertible {
    /// The checkout changed between the WIP commit and the removal (or mid-reclaim).
    case worktreeChanged(String)
    /// `refs/heads/<branch>` is no longer what the reclaim pinned; the branch is left alone.
    case branchMoved(branch: String, expected: String, actual: String)
    /// Git refused the removal and the checkout is not provably free of anything but ignored files.
    case removalRefused(String)
    /// A recovery item's record is gone, owned by a live process, or not a reclaim.
    case recoveryUnavailable(String)
    case branchExists(String)

    public var description: String {
        switch self {
        case .worktreeChanged(let why): return "refusing to reclaim: the worktree changed (\(why))"
        case .branchMoved(let branch, let expected, let actual):
            return "refusing to delete \(branch): it moved from \(expected) to \(actual) since it was pinned"
        case .removalRefused(let why): return "refusing to force-remove the worktree: \(why)"
        case .recoveryUnavailable(let why): return "reclaim recovery unavailable: \(why)"
        case .branchExists(let branch): return "branch \(branch) already exists; nothing was restored"
        }
    }
}

/// Settles `reclaim` records — interrupted or finished worktree removals (D12).
///
/// A reclaim pins the branch tip (and the worktree's head after its WIP commit) under
/// `refs/nucleic-recovery/<op>/{tip,head}` before it removes anything, and journals each step
/// before taking it. This reconciler is both the tail of a reclaim that ran to the end and the
/// launch recovery of one that was killed: from what the repository shows it decides whether the
/// pinned commits are held by the branch or by another ref (pins released), or are all that
/// remains of a deleted branch (pins kept, a `retained` record the user can restore from), or
/// cannot be told (`needsAttention`). It never deletes a branch, a worktree, a journal record
/// other than a completed one, or a recovery ref whose commits are not provably held elsewhere.
public struct GitReclaimReconciler: Sendable {
    let git: GitRunner
    var stashes: GitStashLedger { GitStashLedger(git: git) }

    public init(git: GitRunner) { self.git = git }

    /// Settle every unowned `reclaim` record in `journal`. Records of other kinds and entries
    /// that do not decode are not this reconciler's: only a directory that cannot be listed at
    /// all is reported (as `.unreadable`), since nothing can then be concluded.
    public func settleAll(in journal: GitOperationJournal) async -> [GitOperationReconciler.Settlement] {
        let entries: [GitOperationJournal.Entry]
        do { entries = try journal.entries() } catch {
            return [.unreadable(path: journal.directory, reason: "\(error)")]
        }
        var out: [GitOperationReconciler.Settlement] = []
        for case .record(let listed) in entries where listed.kind == GitOperationRecord.reclaimKind {
            let lease: GitOperationLease?
            do { lease = try journal.claim(listed.operationID) } catch {
                out.append(.unreadable(path: journal.recordPath(listed.operationID), reason: "\(error)"))
                continue
            }
            guard let lease else {
                if FileManager.default.fileExists(atPath: journal.recordPath(listed.operationID)) {
                    out.append(.ownedElsewhere(listed))
                }
                continue
            }
            do { out.append(try await settle(lease)) } catch {
                out.append(.deferred(lease.record, "\(error)"))
            }
        }
        return out
    }

    /// Drive one owned record as far as the repository proves, then release it. Throws only
    /// ``GitOperationSimulatedCrash`` (after abandoning the lease, as death would).
    public func settle(_ lease: GitOperationLease) async throws -> GitOperationReconciler.Settlement {
        guard lease.isHeld else { return .deferred(lease.record, "lease already released") }
        guard lease.record.kind == GitOperationRecord.reclaimKind else {
            lease.abandon()
            return .foreign(lease.record)
        }
        do {
            if lease.record.phase != .completed, lease.record.phase != .needsAttention {
                try await conclude(lease)
            }
        } catch let crash as GitOperationSimulatedCrash {
            lease.abandon()
            throw crash
        } catch {
            let record = lease.record
            lease.abandon()
            return .deferred(record, "\(error)")
        }
        let record = lease.record
        lease.finish()
        switch record.phase {
        case .completed: return .completed(record)
        case .retained: return .retained(record)
        default: return .needsAttention(record)
        }
    }

    /// Bring a reclaim record to a terminal phase from what the repository shows now. Shared by
    /// the reclaim's own tail, its error path, and launch recovery, so a kill at any step is
    /// finished by the code that would have finished it. A `retained` record is only ever moved
    /// forward to `completed` (its commits became reachable elsewhere); never back or sideways.
    public func conclude(_ lease: GitOperationLease) async throws {
        let record = lease.record
        guard let rc = record.reclaim else {
            try attention(lease, "reclaim record without reclaim state")
            return
        }
        let retained = record.phase == .retained
        let cwd = FileManager.default.fileExists(atPath: rc.repoRoot) ? rc.repoRoot : record.commonDir

        // A directory that is still there after the removal began is either untouched (the
        // removal was refused or never ran) or partly deleted. Only a settled, clean checkout at
        // the committed head is provably the first; a partly deleted tree must not be committed
        // as WIP by a retry, so it is left for the user.
        if rc.flavor == .reclaim, rc.step >= .removeIntent,
            FileManager.default.fileExists(atPath: rc.worktreePath) {
            let probe = await GitOperationSafety.probe(rc.worktreePath, git: git)
            guard probe.isSettled, probe.isClean, probe.headOID == (rc.headOID ?? rc.branchTip) else {
                if retained { return }
                try attention(lease, "the worktree directory was partly removed or changed after the "
                    + "removal began; its commits stay pinned" + GitOperationReconciler.describe(probe))
                return
            }
        }

        let protected = rc.protectedOIDs
        for oid in protected {
            let exists = try await git.run(["cat-file", "-e", "\(oid)^{commit}"], in: cwd)
            guard exists.ok else {
                if retained { return }
                try attention(lease, "the pinned commit \(oid) no longer exists")
                return
            }
        }

        if let tip = try await branchTip(rc.branch, in: cwd) {
            // The branch survived: it must still hold everything that was pinned.
            for oid in protected {
                guard try await isAncestor(oid, of: tip, in: cwd) else {
                    if retained { return }
                    try attention(lease, "branch \(rc.branch) is at \(tip), which does not contain the "
                        + "pinned commit \(oid); it stays pinned")
                    return
                }
            }
            try await release(lease, rc, in: cwd)
            try lease.checkpoint(.reclaimConcluded)
            try complete(lease, rc)
            return
        }

        // The branch is gone: its commits live only in the pins unless another ref holds them.
        var merged = true
        for oid in protected {
            let elsewhere = try await reachableElsewhere(oid, in: cwd)
            if !elsewhere { merged = false }
        }
        if merged || rc.flavor == .discard {
            try await release(lease, rc, in: cwd)
            try lease.checkpoint(.reclaimConcluded)
            try complete(lease, rc)
            return
        }
        for pin in rc.pins {
            let current = try await git.run(["rev-parse", "--verify", "--quiet", pin.ref], in: cwd)
            if !current.ok {
                try await stashes.pin(pin.oid, as: pin.ref, in: cwd)
            } else if current.stdout.trimmingCharacters(in: .whitespacesAndNewlines) != pin.oid {
                if retained { return }
                try attention(lease, "recovery ref \(pin.ref) no longer points at \(pin.oid)")
                return
            }
        }
        guard !retained else { return }
        let note = "branch \(rc.branch) was deleted with commits no other branch holds; "
            + "its tip is kept under \(rc.tipRef ?? "a recovery ref")"
        try lease.update {
            $0.phase = .retained
            $0.outcome = .clean
            $0.reclaim?.note = note
        }
    }

    // MARK: user decisions on a retained record

    /// Recreate the deleted branch at its pinned tip, then release the pins (the branch now holds
    /// them) and close the record. Never overwrites a branch that exists.
    @discardableResult
    public func restoreBranch(operationID: String, in journal: GitOperationJournal) async throws -> String {
        guard let lease = try journal.claim(operationID) else {
            throw GitReclaimError.recoveryUnavailable("\(operationID) is not available")
        }
        defer { if lease.isHeld { lease.finish() } }
        guard let rc = lease.record.reclaim, lease.record.kind == GitOperationRecord.reclaimKind,
            let oid = rc.branchTipFinal ?? rc.branchTip
        else { throw GitReclaimError.recoveryUnavailable("\(operationID) holds no branch tip") }
        let cwd = FileManager.default.fileExists(atPath: rc.repoRoot) ? rc.repoRoot : lease.record.commonDir
        guard try await branchTip(rc.branch, in: cwd) == nil else {
            throw GitReclaimError.branchExists(rc.branch)
        }
        try await git.checked(["branch", rc.branch, oid], in: cwd)
        try await release(lease, rc, in: cwd)
        try lease.update { $0.phase = .completed }
        return oid
    }

    /// The user does not want the deleted branch back: drop the pins and close the record.
    public func releaseRecoveryRefs(operationID: String, in journal: GitOperationJournal) async throws {
        guard let lease = try journal.claim(operationID) else {
            throw GitReclaimError.recoveryUnavailable("\(operationID) is not available")
        }
        defer { if lease.isHeld { lease.finish() } }
        guard let rc = lease.record.reclaim, lease.record.kind == GitOperationRecord.reclaimKind else {
            throw GitReclaimError.recoveryUnavailable("\(operationID) is not a reclaim")
        }
        let cwd = FileManager.default.fileExists(atPath: rc.repoRoot) ? rc.repoRoot : lease.record.commonDir
        try await release(lease, rc, in: cwd)
        try lease.update { $0.phase = .completed }
    }

    // MARK: helpers

    private func release(
        _ lease: GitOperationLease, _ rc: GitOperationRecord.ReclaimState, in cwd: String
    ) async throws {
        for pin in rc.pins { try await stashes.unpin(pin.ref, expecting: pin.oid, in: cwd) }
    }

    private func complete(_ lease: GitOperationLease, _ rc: GitOperationRecord.ReclaimState) throws {
        try lease.update {
            $0.phase = .completed
            $0.outcome = rc.step >= .removed ? .clean : .notApplied
        }
    }

    /// `refs/heads/<branch>`'s commit; nil only for a clean "no such branch" (exit 1).
    func branchTip(_ branch: String, in cwd: String) async throws -> String? {
        let result = try await git.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)^{commit}"], in: cwd)
        if result.ok { return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard result.status == 1 else {
            throw GitError.commandFailed(
                command: "git rev-parse refs/heads/\(branch)", status: result.status, stderr: result.stderr)
        }
        return nil
    }

    private func isAncestor(_ oid: String, of ref: String, in cwd: String) async throws -> Bool {
        let result = try await git.run(["merge-base", "--is-ancestor", oid, ref], in: cwd)
        guard result.status == 0 || result.status == 1 else {
            throw GitError.commandFailed(
                command: "git merge-base --is-ancestor", status: result.status, stderr: result.stderr)
        }
        return result.ok
    }

    /// Whether a local branch or remote-tracking ref other than the reclaimed one contains `oid`:
    /// the work is then reachable without the recovery pin. Nucleic's own `refs/nucleic*` refs do
    /// not count (they are pins and anchors, not homes).
    func reachableElsewhere(_ oid: String, in cwd: String) async throws -> Bool {
        let out = try await git.checked(
            ["for-each-ref", "--contains", oid, "--count=1", "--format=%(refname)",
             "refs/heads", "refs/remotes"], in: cwd)
        return !out.isEmpty
    }

    private func attention(_ lease: GitOperationLease, _ reason: String) throws {
        try lease.update {
            $0.attention = .init(reason: reason, phase: $0.phase)
            $0.phase = .needsAttention
        }
    }
}
