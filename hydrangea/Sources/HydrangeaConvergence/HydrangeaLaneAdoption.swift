import Foundation
import HydrangeaCore
import HydrangeaProtocol

/// Turns a standby's lane into the session's worktree (B5 §3.6, steps 3–6). The caller has
/// frozen the lane (stopped following it) and holds the session's claim; it activates the
/// session after `adopt`, or calls `abort` to put everything back as it was.
///
/// 1. **Cut.** With an accepted checkpoint the backend will resume from (`rollBackToCheckpoint`),
///    the undo journal rolls the lane back to it, so a re-run step starts from the files it started
///    with. Otherwise the lane keeps its tip: the turn-boundary resume.
/// 2. **Refuse** a lane with partial paths in the cut, no base, or a base whose commit is not in
///    the repository: the caller falls back to shards for the whole session.
/// 3. **Move** the lane to the destination path (a rename on one filesystem), attaching it as a
///    worktree first if it is still a plain directory. A lane staged at the destination already
///    (B6 slice 2) is adopted in place: nothing moves, there or back on abort.
/// 4. **Branch.** A branch that is missing or already at the base is simply attached. One whose
///    tip differs is moved to the base, its old tip parked under
///    `refs/nucleic/convergence/incoming/<owner>/<branch>`, as phase 1 parks a divergence. A
///    branch checked out in another worktree is refused.
/// 5. **Index** = HEAD's tree (the index is not streamed; the accepted loss of §3.2).
/// 6. **Native copy.** The lane's native resume file, cut at the checkpoint's or native cut's
///    length and verified against its digest, is placed where the backend resumes from. A missing
///    or mismatched copy is reported, and the caller restores it from shards as before.
public struct HydrangeaLaneAdoption: Sendable {
    public struct Request: Sendable {
        public var replica: LaneReplica
        /// The local checkout of the project the lane is a worktree of.
        public var repoPath: String
        public var destination: URL
        public var branch: String
        /// The lane's owner: names the parking ref for a branch tip the adoption moves.
        public var ownerDeviceID: String
        /// Roll back to the accepted checkpoint when there is one with a backend checkpoint or
        /// native cut (the backend resumes from it); otherwise keep the tip.
        public var rollBackToCheckpoint: Bool
        /// Where the backend's native resume file goes, and which lane copy it is.
        public var nativePlacement: URL?
        public var nativeRelativePath: String?
        /// A name for the worktree's administrative directory when the lane must be attached.
        public var worktreeName: String

        public init(
            replica: LaneReplica, repoPath: String, destination: URL, branch: String,
            ownerDeviceID: String, rollBackToCheckpoint: Bool = true,
            nativePlacement: URL? = nil, nativeRelativePath: String? = nil,
            worktreeName: String
        ) {
            self.replica = replica
            self.repoPath = repoPath
            self.destination = destination
            self.branch = branch
            self.ownerDeviceID = ownerDeviceID
            self.rollBackToCheckpoint = rollBackToCheckpoint
            self.nativePlacement = nativePlacement
            self.nativeRelativePath = nativeRelativePath
            self.worktreeName = worktreeName
        }
    }

    /// An adoption that went through, with what `abort` needs to undo it.
    public struct Adopted: Sendable {
        public let worktree: URL
        public let branch: String
        public let base: String
        /// The cut the worktree holds: the accepted checkpoint, or nil for the tip.
        public let cut: LaneAcceptedCheckpoint?
        public let rolledBack: Bool
        /// The placed native file, verified; nil when the caller must restore it from shards.
        public let nativeTranscript: URL?
        public let parkedRef: String?
        /// The lane already was the destination (B6 slice 2: an elected standby stages it at the
        /// session's final path), so nothing was moved and nothing is moved back on abort.
        public let inPlace: Bool
        fileprivate let lanePath: URL
        fileprivate let rollback: LaneRollback?
        fileprivate let previousBranchTip: String?
        fileprivate let attachedHere: Bool
    }

    public enum Failure: Error, Sendable, Equatable {
        case laneNotReady
        case partialPaths([String])
        case noBase
        case baseNotHere(String)
        case attachFailed
        case branchCheckedOutElsewhere(String)
        case git(String)
    }

    public let git: GitRunner

    public init(git: GitRunner = GitRunner()) {
        self.git = git
    }

    public static let incomingRefPrefix = "refs/nucleic/convergence/incoming"

    public func adopt(_ request: Request) async throws -> Adopted {
        let replica = request.replica
        guard !replica.isResetting, replica.cursor != nil else { throw Failure.laneNotReady }
        let worktree = LaneWorktree(git: git)
        let lane = replica.treeRoot

        var rollback: LaneRollback?
        var cut: LaneAcceptedCheckpoint?
        if request.rollBackToCheckpoint, let checkpoint = replica.state.checkpoint,
            checkpoint.checkpoint != nil || checkpoint.nativeCut != nil
        {
            rollback = replica.rollBack()
            if rollback != nil { cut = checkpoint }
        }
        func undoCut() { if let rollback { replica.undo(rollback) } }

        guard replica.state.partialPaths.isEmpty else {
            undoCut()
            throw Failure.partialPaths(replica.state.partialPaths)
        }
        guard let base = replica.state.base else {
            undoCut()
            throw Failure.noBase
        }
        guard await worktree.hasCommit(base, in: request.repoPath) else {
            undoCut()
            throw Failure.baseNotHere(base)
        }
        let ref = "refs/heads/\(request.branch)"
        let holder: String?
        do {
            holder = try await checkedOut(ref, in: request.repoPath, except: lane)
        } catch {
            undoCut()
            throw Failure.git("worktree list: \(error)")
        }
        if let holder {
            undoCut()
            throw Failure.branchCheckedOutElsewhere(holder)
        }

        var attachedHere = false
        if !LaneWorktree.isAttached(lane) {
            guard await worktree.attach(
                lane, repo: request.repoPath, base: base, name: request.worktreeName)
            else {
                undoCut()
                throw Failure.attachFailed
            }
            attachedHere = true
        } else if await worktree.head(lane) != base {
            guard await worktree.moveHead(lane, to: base) else {
                undoCut()
                throw Failure.attachFailed
            }
        }

        let inPlace = Self.samePath(lane, request.destination)
        if !inPlace {
            do {
                try worktree.move(lane, to: request.destination)
            } catch {
                if attachedHere { await detach(lane, repo: request.repoPath) }
                undoCut()
                throw Failure.git("move: \(error)")
            }
        }

        let destination = request.destination
        let previousTip = await revParse(ref, in: request.repoPath)
        var parkedRef: String?
        do {
            // h3-sdk-fix-6-r2 (review sdk-3 F-2): `--no-deref` on every ref update of an adoption. Without it a branch
            // that is a symbolic ref to another moved the OTHER branch to the lane's base, with no ancestry check (E,
            // 2.47.3); the runner's step 5b now refuses such a named ref before git runs.
            if let previousTip, previousTip != base {
                let park = "\(Self.incomingRefPrefix)/\(request.ownerDeviceID)/\(request.branch)"
                _ = try await git.checked(["update-ref", "--no-deref", park, previousTip], in: request.repoPath)
                parkedRef = park
                _ = try await git.checked(
                    ["update-ref", "--no-deref", ref, base, previousTip], in: request.repoPath)
            } else if previousTip == nil {
                _ = try await git.checked(
                    ["update-ref", "--no-deref", ref, base, String(repeating: "0", count: base.count)],
                    in: request.repoPath)
            }
            _ = try await git.checked(["symbolic-ref", "HEAD", ref], in: destination.path)
            // HEAD's tree into the index, files untouched.
            _ = try? await git.run(["reset", "-q", "--mixed"], in: destination.path, timeout: 120)
        } catch {
            await restoreBranch(ref, previousTip: previousTip, parked: parkedRef, repo: request.repoPath)
            if !inPlace { try? worktree.move(destination, to: lane) }
            _ = await worktree.moveHead(lane, to: base)
            if attachedHere { await detach(lane, repo: request.repoPath) }
            undoCut()
            throw Failure.git("branch: \(error)")
        }

        var native: URL?
        if let placement = request.nativePlacement, let relativePath = request.nativeRelativePath {
            native = placeNative(
                replica: replica, relativePath: relativePath, cut: cut?.nativeBoundary
                    ?? replica.state.checkpoint?.nativeBoundary,
                placement: placement, atTip: cut == nil)
        }
        return Adopted(
            worktree: destination, branch: request.branch, base: base, cut: cut,
            rolledBack: rollback != nil, nativeTranscript: native, parkedRef: parkedRef,
            inPlace: inPlace, lanePath: lane, rollback: rollback, previousBranchTip: previousTip,
            attachedHere: attachedHere)
    }

    /// The session was activated: the rollback's saved tip is no longer needed.
    public func commit(_ adopted: Adopted, replica: LaneReplica) {
        if let rollback = adopted.rollback { replica.commit(rollback) }
    }

    /// Puts the lane back where it was, as it was: the native file removed, the branch restored
    /// (its parked tip back, or the branch removed if adoption created it), the worktree moved
    /// back and detached at the base, and the tip the rollback replaced restored.
    public func abort(_ adopted: Adopted, replica: LaneReplica, repoPath: String) async {
        if let native = adopted.nativeTranscript { try? FileManager.default.removeItem(at: native) }
        let ref = "refs/heads/\(adopted.branch)"
        _ = try? await git.run(
            ["update-ref", "--no-deref", "HEAD", adopted.base], in: adopted.worktree.path,
            timeout: 30)
        await restoreBranch(
            ref, previousTip: adopted.previousBranchTip, parked: adopted.parkedRef, repo: repoPath)
        let worktree = LaneWorktree(git: git)
        if !adopted.inPlace { try? worktree.move(adopted.worktree, to: adopted.lanePath) }
        if adopted.attachedHere { await detach(adopted.lanePath, repo: repoPath) }
        if let rollback = adopted.rollback { replica.undo(rollback) }
    }

    // MARK: - Pieces

    /// Whether two URLs name the same directory (symlinks resolved).
    static func samePath(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath().path
            == b.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func restoreBranch(
        _ ref: String, previousTip: String?, parked: String?, repo: String
    ) async {
        // h3-sdk-fix-6-r2 (review sdk-3 F-2): `--no-deref`, as above; a dereferencing `update-ref -d` of a symbolic
        // branch deleted the branch it names (E, 2.47.3: `main` gone, the symbolic ref left).
        if let previousTip {
            _ = try? await git.run(["update-ref", "--no-deref", ref, previousTip], in: repo, timeout: 30)
        } else {
            _ = try? await git.run(["update-ref", "--no-deref", "-d", ref], in: repo, timeout: 30)
        }
        if let parked {
            _ = try? await git.run(["update-ref", "--no-deref", "-d", parked], in: repo, timeout: 30)
        }
    }

    /// Unlinks a worktree attached for this adoption, keeping the files: the lane is a plain
    /// directory again.
    private func detach(_ lane: URL, repo: String) async {
        // h3-sdk-fix-4-p1 (lane review 2, S1-A): the lane's folder reached from its anchor with no link followed (the
        // walk `LaneWorktree.attach` checked); its `.git` removed through that walk's descriptors (a file or a link
        // unlinked as itself, a directory emptied through its own descriptor, nothing on another volume entered),
        // never by path. A folder no longer reached so keeps its `.git` (nothing is removed through a link).
        let folder = LaneFolder(root: lane, checkout: repo, nodeRoot: nil)
        // Review MF5: the admin directory only when it is the lane's own entry of `repo`'s registry (its `commondir`
        // names `repo`'s common directory and its `gitdir` names `<lane>/.git`; the common directory's parent resolved,
        // review S11); an entry of any other repository or worktree that the agent-written `.git` names stays.
        let adminEntry = HostGitSDKWorktreeAdmin.laneEntry(lane: lane.path, repository: repo)
            .map { (common: $0.commonDirectory, name: $0.name) }
        if let adminEntry {
            try? HostGitSDKWorktreeAdmin.removeAdminDirectory(
                commonDirectory: adminEntry.common, named: adminEntry.name, profileRoot: nil)
        }
        if folder.refusal == nil { try? folder.removeEntry(".git") }
        if let adminEntry {
            _ = try? HostGitSDKWorktreeAdmin.prune(commonDirectory: adminEntry.common, path: lane.path, profileRoot: nil)
        }
    }

    private func revParse(_ ref: String, in repo: String) async -> String? {
        guard let result = try? await git.run(
            ["rev-parse", "--verify", "-q", ref], in: repo, timeout: 30),
            result.ok
        else { return nil }
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return sha.isEmpty ? nil : sha
    }

    /// The worktree (other than `lane`) that has `ref` checked out, if any.
    ///
    /// h3-sdk-int-4 (assigned correction two): `worktree list` runs WITHOUT the profile and is bounded by the runner's
    /// cap for such reads (`HostGitHardening.unprofiledReadTimeout`); killed at the cap it throws
    /// `HostGitSDKRefusal.readTimedOut` (h3-sdk-fix-7: there is no include look). That refusal is thrown,
    /// never read as "no other worktree holds it" (before: `try?` gave nil and the adoption moved the branch). A
    /// non-zero exit is a failure too: git's `worktree list` always names at least the main worktree and exits 0, so
    /// no exit status means "no worktrees" (128: a fatal error such as a repository git cannot read; 129: a usage
    /// error); before, every one of them read as "nobody holds it" as well.
    private func checkedOut(_ ref: String, in repo: String, except lane: URL) async throws -> String? {
        let result = try await git.run(
            ["worktree", "list", "--porcelain"], in: repo, timeout: HostGitHardening.unprofiledReadTimeout)
        guard result.ok else {
            throw GitError.commandFailed(
                command: "git worktree list --porcelain", status: result.status, stderr: result.stderr)
        }
        var path: String?
        let lanePath = lane.standardizedFileURL.resolvingSymlinksInPath().path
        for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                path = String(line.dropFirst("worktree ".count))
            } else if line == "branch \(ref)", let holder = path {
                let resolved = URL(fileURLWithPath: holder).resolvingSymlinksInPath().path
                if resolved != lanePath { return holder }
            }
        }
        return nil
    }

    /// Copies the lane's native file to `placement`, cut at `cut.byteLength` and verified against
    /// its digest; at the tip with no cut, the whole copy. Nil when it is missing or mismatched.
    private func placeNative(
        replica: LaneReplica, relativePath: String, cut: NativeCut?, placement: URL, atTip: Bool
    ) -> URL? {
        guard let source = replica.nativeFile(relativePath),
            let data = FileManager.default.contents(atPath: source.path)
        else { return nil }
        var bytes = data
        if let cut, !atTip, cut.byteLength > 0 {
            guard UInt64(data.count) >= cut.byteLength else { return nil }
            bytes = data.prefix(Int(cut.byteLength))
            if !cut.sha256.isEmpty, HydrangeaLaneKey.digest(bytes) != cut.sha256.lowercased() {
                return nil
            }
        }
        let fm = FileManager.default
        // Already there byte for byte (a standby staged it): left alone, so a process that has it
        // open keeps the same file.
        if fm.contents(atPath: placement.path) == bytes { return placement }
        try? fm.createDirectory(
            at: placement.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? bytes.write(to: placement, options: .atomic)) != nil else { return nil }
        return placement
    }
}
