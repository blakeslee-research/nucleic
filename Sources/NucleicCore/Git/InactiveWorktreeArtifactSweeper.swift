import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import HydrangeaCore

// os.Logger on Darwin; HydrangeaCore's PortableLogging.swift shim elsewhere.
#if canImport(os)
import os
#endif

private let sweeperLog = Logger(subsystem: "com.nucleic", category: "worktree")

/// Frequently reclaims generated build/dependency output from linked worktrees whose sessions
/// are not doing work. The loop is intentionally independent of auto-archive policy: one build can
/// add gigabytes during a single turn, so waiting hours or days to reclaim the checkout is too late.
public actor InactiveWorktreeArtifactSweeper {
    public static let defaultInterval: Duration = .seconds(60)

    private let database: any SessionMetadataStore
    private let worktrees: any WorktreeManaging
    private let interval: Duration
    /// B9 W3: the session whose lane the Hydrangea node keeps at a path (a staged standby's tree,
    /// or a session mirror's, which can sit at a tombstone's `<base>/<slug>`), or nil. Such a path
    /// is the node's, and never cleaned here. Nil: no node is asked.
    private let laneTreeOwner: (@Sendable (String) async -> SessionID?)?

    /// Last session mutation observed after a successful clean. The minute loop still notices an
    /// active→inactive transition promptly, but does not walk a large, unchanged checkout again on
    /// every pass. A later turn advances `updatedAt`, making it eligible again when that turn ends.
    private var cleanupWatermarks: [SessionID: Date] = [:]

    /// H3: sessions whose chat folder was skipped because its `.git` pointer names an admin folder that does not
    /// exist (see `missingAdminFolder(ofWorktreeAt:)`), with the admin folder the pointer named. A skipped folder also
    /// carries a watermark (the same one a cleaned folder gets), so it is not looked at again each minute; it is
    /// looked at again when its session changes (`updatedAt` moves past the watermark) or when what its pointer says
    /// is no longer this record (the admin folder exists again, the pointer names another path or changed shape, the
    /// `.git` entry is gone): one pointer read (4 KiB at most) and one `lstat` per skipped folder per sweep, no git.
    private var orphanedAdminFolders: [SessionID: String] = [:]

    /// Sessions whose skipped chat folder was already named in the log: one line per folder per process lifetime. Keyed
    /// by session and pruned with the known sessions (a new session that reuses an old folder path is logged again).
    private var loggedOrphanSessions: Set<SessionID> = []

    /// How many skip lines were written to the log. Internal, read by the tests: the log itself cannot be observed.
    private(set) var skipLogLines = 0

    /// A pass was deferred because the app's project list is not loaded yet (`HostGitTrust.isPublished`), and the log
    /// said so: once per process. `deferLogLines` is read by the tests: the log itself cannot be observed.
    private var loggedDeferral = false
    private(set) var deferLogLines = 0

    public init(
        database: any SessionMetadataStore, worktrees: any WorktreeManaging,
        interval: Duration = InactiveWorktreeArtifactSweeper.defaultInterval,
        laneTreeOwner: (@Sendable (String) async -> SessionID?)? = nil
    ) {
        self.database = database
        self.worktrees = worktrees
        self.interval = interval
        self.laneTreeOwner = laneTreeOwner
    }

    /// Start the process-lifetime sweep loop. The unstructured task retains this actor until the
    /// process exits, so callers do not need to add maintenance-only state to their app model.
    public nonisolated func start() {
        Task { await self.run() }
    }

    private func run() async {
        while !Task.isCancelled {
            await sweep()
            try? await Task.sleep(for: interval)
        }
    }

    /// Run one pass. Internal so the real-git tests can drive the lifecycle deterministically.
    ///
    /// A session remains protected while a turn is running, provisioning, blocked on approval, or
    /// while a background monitor is armed. Archived sessions use the same in-flight guard because
    /// the UI permits archiving a turn before it stops. Worktree-less/Nvrsion sessions are skipped:
    /// their checkout is the shared project trunk, where another session may build concurrently.
    func sweep() async {
        // Nobody asked for this pass: a refusal of its git is logged and kept in the list of recent git notices, not
        // shown as a red bubble (`HostGitCallOrigin`).
        await HostGitCallOrigin.background { await sweepPass() }
    }

    private func sweepPass() async {
        // Start-up: until the app has published its project list (`loadProjects()`), the host-git trust knows no
        // project, and the hardened `git clean` below would refuse a healthy chat folder inside the Control folder as a
        // changed pointer, with the "Nucleic stopped running git" banner. Nothing is visited, run or recorded (no
        // watermark, no skip record): the next pass, a minute later, does everything as usual.
        guard HostGitTrust.isPublished else {
            if !loggedDeferral {
                loggedDeferral = true
                deferLogLines += 1
                sweeperLog.notice("inactive sweep deferred: the project list is not loaded yet")
            }
            return
        }
        let transferring = Set((try? await database.allActiveTransfers())?.map(\.sessionID) ?? [])
        let sessions = (try? await database.loadAllSessions()) ?? []
        let knownIDs = Set(sessions.map(\.id))
        cleanupWatermarks = cleanupWatermarks.filter { knownIDs.contains($0.key) }
        orphanedAdminFolders = orphanedAdminFolders.filter { knownIDs.contains($0.key) }
        loggedOrphanSessions = loggedOrphanSessions.filter { knownIDs.contains($0) }

        for session in sessions {
            // H3: what a skipped folder's pointer says is no longer the record (the admin folder exists again, the
            // pointer names another path or changed shape, the `.git` entry is gone): look at the folder anew, past its
            // watermark, so it goes down the normal path below in this very sweep (the hardened call, notice included,
            // for every shape that is not "names a missing folder").
            if let admin = orphanedAdminFolders[session.id],
               session.worktreePath.flatMap(Self.missingAdminFolder(ofWorktreeAt:)) != admin {
                orphanedAdminFolders[session.id] = nil
                cleanupWatermarks[session.id] = nil
            }
            let inactive = !session.status.hasTurnInFlight
                && session.lastTurnDisposition != .waitingBackground
                && session.queuedMessages.isEmpty
            guard inactive,
                  !transferring.contains(session.id),
                  let path = session.worktreePath,
                  let branch = session.branch,
                  let baseSHA = session.baseSHA,
                  FileManager.default.fileExists(atPath: path),
                  cleanupWatermarks[session.id].map({ $0 < session.updatedAt }) ?? true
            else { continue }
            // The node's tree, not this row's: skipped until the row changes again.
            if let laneTreeOwner, await laneTreeOwner(path) != nil {
                cleanupWatermarks[session.id] = session.updatedAt
                continue
            }
            // H3: git is not run for a chat folder whose `.git` pointer names an admin folder that is gone. That
            // is not a repository the app's git can say anything about (the hardened call would refuse it as a
            // changed pointer, and the user would be told so, every minute, for a folder nobody works in). The
            // folder is recorded like a handled one. Every other shape still goes to the hardened call below.
            if let admin = Self.missingAdminFolder(ofWorktreeAt: path) {
                cleanupWatermarks[session.id] = session.updatedAt
                orphanedAdminFolders[session.id] = admin
                if loggedOrphanSessions.insert(session.id).inserted {
                    skipLogLines += 1
                    sweeperLog.notice(
                        "inactive sweep skipped a chat folder whose git pointer names a missing admin folder")
                }
                continue
            }
            orphanedAdminFolders[session.id] = nil

            let worktree = Worktree(
                sessionID: session.id, path: path, branch: branch, baseSHA: baseSHA,
                createdAt: session.createdAt)
            do {
                try await worktrees.cleanBuildArtifacts(in: worktree)
                cleanupWatermarks[session.id] = session.updatedAt
            } catch {
                // Best-effort: leave the watermark unchanged so the next minute pass retries.
            }
        }
    }

    // MARK: - The orphan check (no git)

    /// The admin folder named by the folder's `.git` pointer, when, and only when, the pointer is certainly one that
    /// names a folder that does not exist: `<path>/.git` is a regular file (opened without following a link, never a
    /// FIFO or a directory), its content is read with the bounded read the resolver uses for the same file
    /// (`SessionFileOpen.readRegularFile` at `HostGitLocationResolver.pointerReadLimit`; trailing `\n` and `\r` bytes
    /// cut; a NUL or invalid UTF-8 is no pointer), it is `gitdir: ` followed by an ABSOLUTE path with no `.` or `..`
    /// component (found on the BYTES, cut at 0x2F as the kernel and the resolver cut: a `/` followed by a combining
    /// mark is still a separator here, so the kernel and the resolver's lexical walk cannot name different things),
    /// and `lstat` of that path says there is no such entry (`ENOENT`).
    ///
    /// Nil for everything else: a link or another kind of entry at `.git`, a directory (a main checkout), no `.git`,
    /// an unreadable, oversized or unparsable pointer, a relative or odd target, a target that exists (whatever it is),
    /// an `lstat` that fails for another reason. Those all go to the hardened call as before, notice included.
    ///
    /// For READING the pointer this is never laxer than the resolver: its own reader and parser
    /// (`ResolverFiles.readPointer`, `ResolverPath.pointerTarget`) are private to `HostGitLocationResolver.swift`, so
    /// they are not called here; this reads the same bytes by the same primitive and accepts only a strict subset of
    /// what the resolver accepts as a pointer. It is not a strict subset of the resolver's refusals as a whole: two
    /// shapes the resolver refuses BEFORE it reads the pointer (a chat folder whose own path runs through a link below
    /// an agent-writable root, and a chat folder that is itself a recorded project) are skipped here, without a notice,
    /// when their pointer names a missing folder; no git runs for them either way.
    ///
    /// An admin path that runs through a regular file (`ENOTDIR`) counts as present, not missing (`isAbsent`): the
    /// resolver treats `ENOTDIR` as missing, so this is stricter than the resolver there, and such a folder keeps
    /// going to the hardened call (and its notice). Only noisy, never unsafe; left so until one is seen.
    static func missingAdminFolder(ofWorktreeAt path: String) -> String? {
        let dotGit = (path as NSString).appendingPathComponent(".git")
        guard let data = try? SessionFileOpen.readRegularFile(
            dotGit, limit: HostGitLocationResolver.pointerReadLimit)
        else { return nil }
        var bytes = [UInt8](data)
        while let last = bytes.last, last == 0x0A || last == 0x0D { bytes.removeLast() }
        let prefix = Array("gitdir: ".utf8)
        guard !bytes.contains(0), bytes.count > prefix.count, bytes.starts(with: prefix),
              let target = HostPathBytes.validUTF8(bytes[prefix.count...]),
              target.utf8.first == 0x2F,
              !target.utf8.split(separator: 0x2F, omittingEmptySubsequences: false).contains(where: {
                  $0.elementsEqual([0x2E]) || $0.elementsEqual([0x2E, 0x2E])
              })
        else { return nil }
        return isAbsent(target) ? target : nil
    }

    /// Whether `lstat` of `path` says "no such entry". A path the kernel cannot be given, or any other failure, is
    /// not "absent".
    static func isAbsent(_ path: String) -> Bool {
        HostPathBytes.withKernelPath(path) { kernel -> Bool in
            var info = stat()
            return lstat(kernel, &info) != 0 && errno == ENOENT
        } ?? false
    }
}
