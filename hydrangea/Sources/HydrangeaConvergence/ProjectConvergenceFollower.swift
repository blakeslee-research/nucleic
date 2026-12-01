import Foundation
import HydrangeaProtocol
import HydrangeaCore

/// Live project convergence, phase 1 ("follow the lane"): the Git half that turns another
/// writer's already-indexed project pin into this device's refs and root checkout. The node's
/// follow loop (`HydrangeaNodeConvergence`) drives it; it moved here from the app with B5
/// (hydrangea/docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §2.1), and the ref prefixes are unchanged so
/// markers and parked refs written by the app's copy keep their meaning.
///
/// Materialization used to be the only path from a peer's shards to files: it replayed the origin's
/// root checkout once, at dispatch, and nothing moved the copy again until the next dispatch. This
/// follower runs every time a followed writer's lanes advance, after
/// `HydrangeaService.applyFollowedPinObjects` has indexed the pin's objects into the repository.
///
/// Two rules keep it safe without the mesh ref lease and op stream later phases add:
/// - **Refs only fast-forward.** A local branch behind the writer moves to the writer's tip; one
///   ahead of it is left alone (the writer will follow *us*); a divergence moves nothing and parks
///   the writer's tip under ``incomingRefPrefix`` so no commit is lost and the conflict is visible.
///   A branch checked out in a chat worktree is never moved underneath that chat.
/// - **The root checkout's uncommitted state follows one designated writer** (the origin a
///   materialized copy was bound to), and the host wins: anything local that the last replay did
///   not put there is committed under ``backupRefPrefix`` before the writer's state replaces it.
///   Gitignored files are never read or written.
public struct ProjectConvergenceFollower: Sendable {
    public static let incomingRefPrefix = "refs/nucleic/convergence/incoming/"
    public static let backupRefPrefix = "refs/nucleic/convergence/backup/"
    public static let appliedRefPrefix = "refs/nucleic/convergence/applied/"

    public enum RefOutcome: Sendable, Equatable {
        case unchanged
        case created
        case fastForwarded
        /// The local branch already contains the writer's tip.
        case localAhead
        /// Checked out in a chat's worktree; that chat's branch is its own.
        case checkedOutElsewhere(path: String)
        /// Checked out in the root with local changes git would not fast-forward over; the root
        /// replay (or the next pass) brings it along.
        case deferredDirtyRoot
        /// Neither contains the other. The writer's tip is parked at `parkedRef`.
        case diverged(parkedRef: String)
    }

    public enum RootOutcome: Sendable, Equatable {
        /// This writer is not the root checkout's designated source.
        case notFollowed
        case alreadyConverged
        /// The checked-out branch is not where the writer's root snapshot sits yet (the history
        /// lane can run ahead of the root lane, or the branch diverged); retried next pass.
        case deferred(String)
        case replayed(backupRef: String?)
        /// The pin is no newer than what this device's root lane already applied
        /// (`recordLaneApplied`): replaying it would step the root back over lane-applied edits.
        case supersededByLane
    }

    public struct Report: Sendable, Equatable {
        public var refs: [String: RefOutcome] = [:]
        public var root: RootOutcome = .notFollowed
    }

    private let git: GitRunner
    private let now: @Sendable () -> Date

    public init(git: GitRunner = GitRunner(), now: @escaping @Sendable () -> Date = Date.init) {
        self.git = git
        self.now = now
    }

    /// Apply `pin` (whose objects are already indexed into `repoPath`) to the refs and, when
    /// `followRoot`, to the root checkout's working tree and index.
    public func follow(
        _ pin: HydrangeaMaterializationPin, objects: HydrangeaPinnedCheckoutObjects,
        repoPath: String, followRoot: Bool
    ) async throws -> Report {
        var report = Report()
        let checkouts = try await checkedOutBranches(repoPath: repoPath)
        let rootPath = try await toplevel(repoPath)
        for branch in pin.branches {
            report.refs[branch.ref] = try await followRef(
                branch, writer: pin.sourceDeviceID, repoPath: repoPath, rootPath: rootPath,
                checkouts: checkouts)
        }
        if followRoot {
            report.root = try await replayRoot(pin, objects: objects, rootPath: rootPath)
        }
        return report
    }

    /// The writers among `pins` whose tip for `ref` this checkout's `ref` is strictly behind: a
    /// missing local ref, or a local tip that is an ancestor of theirs. A divergence (neither
    /// contains the other) is not "behind": the follower already parked it, and holding an
    /// integration hostage to it would stop integrations altogether. Sorted, unique.
    public func writersAhead(
        of ref: String, pins: [HydrangeaMaterializationPin], repoPath: String
    ) async -> [String] {
        let local = try? await git.checked(["rev-parse", "--verify", "-q", ref], in: repoPath)
        var behind: Set<String> = []
        for pin in pins {
            guard let tip = pin.branches.first(where: { $0.ref == ref })?.tipSHA else { continue }
            guard let local, !local.isEmpty else {
                behind.insert(pin.sourceDeviceID)
                continue
            }
            if tip == local { continue }
            let pending = try? await git.run(
                ["merge-base", "--is-ancestor", local, tip], in: repoPath)
            if pending?.ok == true { behind.insert(pin.sourceDeviceID) }
        }
        return behind.sorted()
    }

    // MARK: - Refs

    private func followRef(
        _ branch: HydrangeaPinnedBranch, writer: String, repoPath: String, rootPath: String,
        checkouts: [String: String]
    ) async throws -> RefOutcome {
        let incoming = branch.tipSHA
        guard let local = try await resolve(branch.ref, in: repoPath) else {
            // Create-only: the empty old value makes update-ref fail rather than clobber a ref
            // that appeared since the probe.
            // h3-sdk-fix-6-r2 (review sdk-3 F-2): every ref update here is `--no-deref`. Without it a branch that is a
            // symbolic ref to another (`refs/heads/feature` = `ref: refs/heads/main`) moved the OTHER branch (E, 2.47.3:
            // `main` moved; with `--no-deref` the symbolic ref is replaced and `main` is left alone). The runner's step 5b
            // refuses a named ref that is a symbolic ref or has a link on its path or its reflog's anyway.
            try await git.checked(["update-ref", "--no-deref", branch.ref, incoming, ""], in: repoPath)
            return .created
        }
        if local == incoming { return .unchanged }
        if try await isAncestor(incoming, of: local, in: repoPath) { return .localAhead }
        guard try await isAncestor(local, of: incoming, in: repoPath) else {
            let parked = Self.incomingRefPrefix + Self.refComponent(writer) + "/"
                + Self.shortName(branch.ref)
            try await git.checked(["update-ref", "--no-deref", parked, incoming], in: repoPath)
            return .diverged(parkedRef: parked)
        }
        if let path = checkouts[branch.ref] {
            guard Self.samePath(path, rootPath) else { return .checkedOutElsewhere(path: path) }
            // The root's own branch: let git refuse when local edits are in the way. The root
            // replay, when this writer is the root's source, moves it along with the tree.
            let merge = try await git.run(["merge", "--ff-only", "--quiet", incoming], in: rootPath)
            return merge.ok ? .fastForwarded : .deferredDirtyRoot
        }
        // Compare-and-swap on the probed value, so a concurrent local commit is never overwritten.
        try await git.checked(["update-ref", "--no-deref", branch.ref, incoming, local], in: repoPath)
        return .fastForwarded
    }

    // MARK: - Root checkout

    private func replayRoot(
        _ pin: HydrangeaMaterializationPin, objects: HydrangeaPinnedCheckoutObjects,
        rootPath: String
    ) async throws -> RootOutcome {
        let headRef = "refs/heads/\(pin.headBranch)"
        let symbolic = try await git.run(["symbolic-ref", "-q", "HEAD"], in: rootPath)
        guard symbolic.ok,
            symbolic.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == headRef
        else { return .deferred("the root checkout is not on \(pin.headBranch)") }
        guard let head = try await resolve("HEAD", in: rootPath) else {
            return .deferred("the root checkout has no HEAD commit")
        }
        let tip = objects.branchTipSHA
        if head != tip {
            // Only forward: a root that is ahead of (or diverged from) the writer's snapshot is
            // never rewound to it. The writer will pick our commits up through history.
            guard try await isAncestor(head, of: tip, in: rootPath) else {
                return .deferred("the root checkout's \(pin.headBranch) is not behind the writer's")
            }
        }

        let markerRef = Self.appliedRefPrefix + Self.refComponent(pin.sourceDeviceID)
        try await refuseHugeMarker(markerRef, rootPath)
        let lastAppliedTree = try await resolve("\(markerRef)^{tree}", in: rootPath)
        // The index round (D-IDX-5): an empty staged tree beside a non-empty working-files tree and
        // a non-empty tip tree is an index that was emptied or missing at capture; it is treated as
        // unavailable (the branch below), never installed as an empty index.
        var pinnedIndexTree = objects.indexTreeSHA
        if let indexTree = pinnedIndexTree, HydrangeaStagedTree.isEmptyTree(indexTree) {
            let tipTree = try await treeOf(tip, in: rootPath)
            if HydrangeaStagedTree.standsForUnavailableIndex(
                staged: indexTree, worktree: objects.worktreeTreeSHA, headTree: tipTree)
            {
                pinnedIndexTree = nil
            }
        }
        let targetIndexTree: String
        if let indexTree = pinnedIndexTree {
            targetIndexTree = indexTree
        } else {
            // An unmerged or unavailable index at capture: stage nothing beyond the tip.
            targetIndexTree = try await treeOf(tip, in: rootPath)
        }

        // The local state, untracked files included and ignored files excluded, as one tree —
        // built in a scratch index so the real one is untouched until the replay commits to it.
        let scratch = try await scratchIndexPath(rootPath)
        defer { Self.removeScratch(scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
        try await git.checked(["read-tree", head], in: rootPath, env: env)
        try await addAll(in: rootPath, env: env)
        let localTree = try await git.checked(["write-tree"], in: rootPath, env: env)
        let localIndexTree = try await git.checked(["write-tree"], in: rootPath)

        if head == tip, localTree == objects.worktreeTreeSHA, localIndexTree == targetIndexTree {
            try await recordApplied(objects, tip: tip, markerRef: markerRef, rootPath: rootPath)
            return .alreadyConverged
        }

        // The root lane moved the marker past this pin: the root holds the writer's later edits.
        if let floor = try await laneFloor(markerRef, rootPath),
            Self.pin(pin.rootCheckout, isNoNewerThan: floor)
        {
            return .supersededByLane
        }

        // Host wins, with a backup: whatever is here that neither HEAD nor the last replay put
        // here is local work this device made. Commit it where nothing will collect it.
        var backupRef: String?
        let headTree = try await treeOf(head, in: rootPath)
        if localTree != headTree, localTree != lastAppliedTree,
            localTree != objects.worktreeTreeSHA
        {
            let stamp = Int(now().timeIntervalSince1970)
            // h3-sdk-fix-6-r2 (h3-sdk-linux-1): node bookkeeping under `refs/nucleic/…`, never a branch a user sees: made
            // with the package's fixed identity (`HostGitHardening.bookkeepingIdentity`, the snapshotter's), so it
            // neither carries the user's nor fails where git cannot guess one (a Linux node with no git identity).
            let commit = try await git.checked(
                ["commit-tree", "--no-gpg-sign", localTree, "-p", head, "-m",
                 "Nucleic convergence backup before applying \(pin.sourceDeviceID)'s checkout"],
                in: rootPath, env: HostGitHardening.bookkeepingIdentity)
            let ref = Self.backupRefPrefix + "\(stamp)-" + String(commit.prefix(12))
            try await git.checked(["update-ref", "--no-deref", ref, commit], in: rootPath)
            backupRef = ref
        }

        if head != tip {
            // Move the branch without touching files; the two-tree read below carries the working
            // tree from exactly what is on disk to the writer's snapshot.
            try await git.checked(["update-ref", "--no-deref", headRef, tip, head], in: rootPath)
        }
        try await git.checked(
            ["read-tree", "-u", "-m", localTree, objects.worktreeTreeSHA], in: rootPath, env: env)
        // Review MF3: the root's real index is built in a package-owned index (read and refreshed there), then
        // installed by git's lock protocol relative to a descriptor of the git directory, so a link an agent put at
        // `<G>/index` is replaced, never written through (git's own lockfile follows it).
        let staged = try await scratchIndexPath(rootPath)
        defer { Self.removeScratch(staged) }
        try await git.checked(["read-tree", targetIndexTree], in: rootPath, env: ["GIT_INDEX_FILE": staged])
        _ = try? await git.run(["update-index", "-q", "--refresh"], in: rootPath, env: ["GIT_INDEX_FILE": staged])
        try Self.installIndex(from: staged, rootPath: rootPath)
        try await recordApplied(objects, tip: tip, markerRef: markerRef, rootPath: rootPath)
        return .replayed(backupRef: backupRef)
    }

    /// The marker the next replay compares against to tell local work from what it applied. A
    /// ref, not memory, so a relaunch does not mistake the last replay for local edits.
    private func recordApplied(
        _ objects: HydrangeaPinnedCheckoutObjects, tip: String, markerRef: String,
        rootPath: String
    ) async throws {
        try await refuseHugeMarker(markerRef, rootPath)
        if try await resolve("\(markerRef)^{tree}", in: rootPath) == objects.worktreeTreeSHA,
            try await laneFloor(markerRef, rootPath) == nil
        {
            return
        }
        let commit = try await git.checked(
            ["commit-tree", "--no-gpg-sign", objects.worktreeTreeSHA, "-p", tip, "-m",
             "Nucleic convergence marker"],
            in: rootPath, env: HostGitHardening.bookkeepingIdentity)
        try await git.checked(["update-ref", "--no-deref", markerRef, commit], in: rootPath)
    }

    // MARK: - Root lane

    /// The newest root pin a root lane covers: the writer's owner generation and snapshot
    /// sequence. A pin at or below it is older than the state the lane put in the root.
    public struct LaneFloor: Sendable, Equatable {
        public var generation: UInt64
        public var seq: UInt64

        public init(generation: UInt64, seq: UInt64) {
            self.generation = generation
            self.seq = seq
        }
    }

    /// Moves the applied marker along with the root lane (B5 root lanes): after the lane wrote
    /// files into the root checkout, `refs/nucleic/convergence/applied/<writer>` names a tree
    /// holding what the lane put there and carries `floor`, so that when the lane detaches the
    /// next replay (a) does not mistake lane-applied files for local work and (b) skips a pin
    /// older than the lane's state instead of replaying it over lane-applied edits.
    ///
    /// - `touched` nil: the whole in-scope local state (untracked included, ignored excluded) is
    ///   the marker. The lane's first reset is this case: the root then equals the writer's.
    /// - `touched` given: the existing marker (HEAD's tree when there is none) with just those
    ///   paths taken from disk (nil digest: removed), which is exactly what the lane wrote.
    ///
    /// Returns whether the marker moved.
    @discardableResult
    public func recordLaneApplied(
        writer: String, repoPath: String, floor: LaneFloor?, touched: [String: String?]? = nil
    ) async throws -> Bool {
        let rootPath = try await toplevel(repoPath)
        guard let head = try await resolve("HEAD", in: rootPath) else { return false }
        let markerRef = Self.appliedRefPrefix + Self.refComponent(writer)
        let scratch = try await scratchIndexPath(rootPath)
        defer { Self.removeScratch(scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
        try await refuseHugeMarker(markerRef, rootPath)
        let existing = try await resolve("\(markerRef)^{tree}", in: rootPath)
        if let touched {
            try await git.checked(["read-tree", existing ?? head], in: rootPath, env: env)
            var present: [String] = []
            var gone: [String] = []
            for path in touched.keys.sorted() {
                let full = (rootPath as NSString).appendingPathComponent(path)
                if touched[path] != nil,
                    (try? FileManager.default.attributesOfItem(atPath: full)) != nil
                {
                    present.append(path)
                } else {
                    gone.append(path)
                }
            }
            for batch in Self.batches(present) {
                try await git.checked(["update-index", "--add", "--"] + batch, in: rootPath, env: env)
            }
            for batch in Self.batches(gone) {
                try await git.checked(
                    ["update-index", "--force-remove", "--"] + batch, in: rootPath, env: env)
            }
        } else {
            try await git.checked(["read-tree", head], in: rootPath, env: env)
            try await addAll(in: rootPath, env: env)
        }
        let tree = try await git.checked(["write-tree"], in: rootPath, env: env)
        if tree == existing, try await laneFloor(markerRef, rootPath) == floor { return false }
        var message = "Nucleic convergence marker"
        if let floor { message += "\n\n\(Self.floorKey)\(floor.generation).\(floor.seq)" }
        let commit = try await git.checked(
            ["commit-tree", "--no-gpg-sign", tree, "-p", head, "-m", message], in: rootPath,
            env: HostGitHardening.bookkeepingIdentity)
        try await git.checked(["update-ref", "--no-deref", markerRef, commit], in: rootPath)
        return true
    }

    private static let floorKey = "lane-floor="

    /// The floor a marker carries, if the root lane stamped one.
    /// h3-sdk-fix-9 (S8-1): the marker's message is read with a 64 KiB limit. The follower writes it itself
    /// (`Nucleic convergence marker`, then at most `lane-floor=<UInt64>.<UInt64>`: under 100 bytes), but the marker ref
    /// is agent-writable, and a planted commit can hold gigabytes for a megabyte of disk. Past the limit the runner kills
    /// git and THROWS (`HostGitSDKRefusal.readOutputTooLarge`); the throw leaves this function and the follow, never
    /// read as "no floor".
    private func laneFloor(_ markerRef: String, _ rootPath: String) async throws -> LaneFloor? {
        let result = try await git.run(
            ["log", "-1", "--format=%B", markerRef, "--"], in: rootPath, outputLimit: 64 << 10)
        guard result.ok else { return nil }
        for line in result.stdout.split(separator: "\n") where line.hasPrefix(Self.floorKey) {
            let parts = line.dropFirst(Self.floorKey.count).split(separator: ".")
            if parts.count == 2, let generation = UInt64(parts[0]), let seq = UInt64(parts[1]) {
                return LaneFloor(generation: generation, seq: seq)
            }
        }
        return nil
    }

    /// h3-sdk-fix-10 (INT7-GUARD): refuses a marker that is not a small commit BEFORE git reads it. The marker ref is
    /// agent-writable, and `rev-parse <marker>^{tree}` or `log -1` of a planted commit with a multi-megabyte message
    /// inflates it in a git child (about 1-2 GB for 4.7 MB), whatever limit the caller puts on the output.
    ///
    /// ONE call asks git for the name, TYPE and SIZE of what the ref names (`for-each-ref --format=%(refname)
    /// %(objecttype) %(objectsize) <markerRef>`, output limit 4096): git reads the object's header only, never inflates
    /// it, and does not peel a tag, so an annotated tag (or a chain of them) on a huge commit is seen as a `tag`. A ref
    /// that does not exist prints NOTHING and exits 0 (unlike `cat-file -s`, which dies with an error line longer than
    /// any small limit), so:
    /// - no output, or no line for exactly this ref: no marker yet, and every site goes on as before the guard. The
    ///   pattern also lists refs BELOW the marker's name, which honest git never makes while the marker exists but a
    ///   planted `packed-refs` line can: such a ref is ignored (the line of another ref is skipped) when it can be
    ///   listed, and refuses the follow (next item) when it makes the listing fail;
    /// - a non-zero exit of the call: THROWS `HostGitSDKRefusal.repositoryStateTooLarge` (fail closed). An honest
    ///   repository never fails this call (no marker is exit 0 and no output), and a planted ref below the marker's name
    ///   whose object is garbage could otherwise fail the listing while the later `rev-parse <marker>^{tree}` and `log`
    ///   still read, and inflate, a huge marker commit. When git itself is broken in the repository, the site refuses
    ///   here instead of going on with "no marker" as it would after a failed `rev-parse`;
    /// - an object type other than `commit` (the follower only ever writes commits, so a tag, tree or blob here is
    ///   planted), a size over 64 KiB (65,536 bytes passes; the follower's marker is about 300 bytes), a line that is not
    ///   three fields, two lines for the exact ref, or a size that is not a number: THROWS
    ///   `HostGitSDKRefusal.repositoryStateTooLarge` (fail closed);
    /// - more output than 4096 bytes: the runner throws `readOutputTooLarge` (only a folder of many refs under a
    ///   missing marker's name can make that).
    private func refuseHugeMarker(_ markerRef: String, _ rootPath: String) async throws {
        let result = try await git.run(
            ["for-each-ref", "--format=%(refname) %(objecttype) %(objectsize)", markerRef],
            in: rootPath, outputLimit: 4096)
        guard result.ok else { throw HostGitSDKRefusal.repositoryStateTooLarge }
        var seen: (type: Substring, size: Substring)?
        for line in result.stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: false)
            guard fields.count == 3 else { throw HostGitSDKRefusal.repositoryStateTooLarge }
            guard fields[0] == markerRef else { continue }
            guard seen == nil else { throw HostGitSDKRefusal.repositoryStateTooLarge }
            seen = (fields[1], fields[2])
        }
        guard let marker = seen else { return }
        guard marker.type == "commit", let size = Int(marker.size), (0...(64 << 10)).contains(size) else {
            throw HostGitSDKRefusal.repositoryStateTooLarge
        }
    }

    static func pin(_ head: HydrangeaPinnedHead, isNoNewerThan floor: LaneFloor) -> Bool {
        if head.ownerGeneration != floor.generation { return head.ownerGeneration < floor.generation }
        return head.snapshotSeq <= floor.seq
    }

    private static func batches(_ paths: [String], size: Int = 200) -> [[String]] {
        stride(from: 0, to: paths.count, by: size).map {
            Array(paths[$0..<min($0 + size, paths.count)])
        }
    }

    // MARK: - Git helpers

    private func resolve(_ rev: String, in path: String) async throws -> String? {
        let result = try await git.run(["rev-parse", "--verify", "-q", rev], in: path)
        let sha = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.ok && !sha.isEmpty ? sha : nil
    }

    private func treeOf(_ commit: String, in path: String) async throws -> String {
        try await git.checked(["rev-parse", "\(commit)^{tree}"], in: path)
    }

    private func isAncestor(_ ancestor: String, of descendant: String, in path: String)
        async throws -> Bool
    {
        let result = try await git.run(
            ["merge-base", "--is-ancestor", ancestor, descendant], in: path)
        switch result.status {
        case 0: return true
        case 1: return false
        default:
            throw GitError.commandFailed(
                command: "git merge-base --is-ancestor", status: result.status,
                stderr: result.stderr)
        }
    }

    /// h3-sdk-int-4 (assigned correction two): this and the two reads below run WITHOUT the profile; each is bounded by
    /// the runner's cap for reads without the profile (`HostGitHardening.unprofiledReadTimeout`, 30 s, was the runner's
    /// 600 s), and a read killed at the cap throws `HostGitSDKRefusal.readTimedOut` (h3-sdk-fix-7: there is no include
    /// look), which ends this `follow` (the follower runs it holding the mesh ref lease).
    private func toplevel(_ path: String) async throws -> String {
        try await git.checked(
            ["rev-parse", "--show-toplevel"], in: path, timeout: HostGitHardening.unprofiledReadTimeout)
    }

    /// A fresh scratch index in the package's own folder (H3, review MF1), never under the repository's git directory,
    /// which an agent writes: there a crafted entry (`../x`) swapped in before `add -A` hashes a file outside the work
    /// tree into the objects. The caller removes it (`removeScratch`).
    private func scratchIndexPath(_ rootPath: String) async throws -> String {
        let gitDirectory = try await git.checked(
            ["rev-parse", "--absolute-git-dir"], in: rootPath, timeout: HostGitHardening.unprofiledReadTimeout)
        guard let path = HostGitSDKProfile.scratchIndexPath(gitDirectory: gitDirectory, purpose: "convergence") else {
            throw HostGitSDKRefusal.profileUnavailable
        }
        return path
    }

    private static func removeScratch(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + ".lock")
    }

    /// `add -A` into the package-owned index `env` names, every gitlink of that index excluded by a literal pathspec
    /// (H3, review MF2): a whole-tree `add` starts `git status` inside each populated submodule with a stat-dirty file,
    /// with that submodule's own config, so its clean filter would run on the host. The listing (`ls-files -s`) starts
    /// no child and reads the same index, which only the package writes. A moved submodule pointer is therefore not
    /// recorded by this `add` (its entry keeps the id the index was seeded with). Above 256 KiB of excludes: refused.
    private func addAll(in rootPath: String, env: [String: String]) async throws {
        let listing = try await git.run(["ls-files", "-z", "-s"], in: rootPath, env: env, outputLimit: 256 << 20)
        guard listing.ok else {
            throw GitError.commandFailed(command: "git ls-files -s", status: listing.status, stderr: listing.stderr)
        }
        var excludes: [String] = []
        var bytes = 0
        for record in listing.stdout.split(separator: "\0", omittingEmptySubsequences: true) {
            guard record.hasPrefix("160000 "), let tab = record.firstIndex(of: "\t") else { continue }
            let spec = ":(exclude,literal)" + record[record.index(after: tab)...]
            guard !excludes.contains(spec) else { continue }
            bytes += spec.utf8.count + 1
            excludes.append(spec)
        }
        guard bytes <= 256 * 1024 else { throw HostGitSDKRefusal.profileUnavailable }
        try await git.checked(excludes.isEmpty ? ["add", "-A"] : ["add", "-A", "--", "."] + excludes, in: rootPath, env: env)
    }

    /// Installs the package-owned index at `source` as the root's real index (H3, review MF3): git's lock protocol
    /// (`index.lock` created `O_EXCL | O_NOFOLLOW`, written, `fsync`ed, `renameat` onto `index`), every step relative to
    /// a descriptor of the git directory the location check found, opened without following a link. A link at
    /// `<G>/index` is replaced as an entry, never written through. A lock held by another git fails the replay.
    private static func installIndex(from source: String, rootPath: String) throws {
        guard let data = FileManager.default.contents(atPath: source),
            case .success(let found?) = HostGitHardening.location(cwd: rootPath, args: ["read-tree"])
        else { throw HostGitSDKRefusal.profileUnavailable }
        #if os(Windows)
        try data.write(to: URL(fileURLWithPath: found.gitDirectory + "/index"), options: .atomic)
        #else
        let directory = open(found.gitDirectory, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw HostGitSDKRefusal.linkBelowRoot }
        defer { _ = close(directory) }
        // The app's rule since int-4a P2 (h3-sdk-fix-4-p2): a new `index` is 0666 under the process's umask, as git
        // creates `index.lock`; one that REPLACES a regular `index` takes that file's permission bits (`& 0o777`, read
        // without following a link), set with `fchmod` on the lock's descriptor before the rename, so a group-shared
        // repository keeps its group bits (git's `adjust_shared_perm` gave them).
        var replaced = stat()
        let replacedMode: mode_t? = fstatat(directory, "index", &replaced, AT_SYMLINK_NOFOLLOW) == 0
            && (replaced.st_mode & S_IFMT) == S_IFREG ? replaced.st_mode & 0o777 : nil
        let lock = openat(directory, "index.lock", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
        guard lock >= 0 else {
            throw GitError.commandFailed(
                command: "install index", status: 128, stderr: "unable to create index.lock (errno \(errno))")
        }
        if let replacedMode, fchmod(lock, replacedMode) != 0 {
            _ = close(lock)
            _ = unlinkat(directory, "index.lock", 0)
            throw GitError.commandFailed(command: "install index", status: 128, stderr: "index mode not set")
        }
        var written = 0
        let bytes = [UInt8](data)
        var ok = true
        while written < bytes.count {
            let count = bytes.withUnsafeBytes { write(lock, $0.baseAddress! + written, bytes.count - written) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else {
                ok = false
                break
            }
            written += count
        }
        ok = ok && fsync(lock) == 0
        _ = close(lock)
        guard ok, renameat(directory, "index.lock", directory, "index") == 0 else {
            _ = unlinkat(directory, "index.lock", 0)
            throw GitError.commandFailed(command: "install index", status: 128, stderr: "index not installed")
        }
        #endif
    }

    /// `refs/heads/<branch>` → worktree path, for every worktree with a branch checked out.
    private func checkedOutBranches(repoPath: String) async throws -> [String: String] {
        let listing = try await git.checked(
            ["worktree", "list", "--porcelain"], in: repoPath, timeout: HostGitHardening.unprofiledReadTimeout)
        var result: [String: String] = [:]
        var currentPath: String?
        for line in listing.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") {
                currentPath = String(line.dropFirst("worktree ".count))
            } else if line.hasPrefix("branch "), let path = currentPath {
                result[String(line.dropFirst("branch ".count))] = path
            }
        }
        return result
    }

    private static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        URL(fileURLWithPath: lhs).resolvingSymlinksInPath().standardizedFileURL.path
            == URL(fileURLWithPath: rhs).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func shortName(_ ref: String) -> String {
        ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    }

    /// Device IDs are opaque; keep a ref component to characters `check-ref-format` accepts.
    static func refComponent(_ value: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        let mapped = String(value.map { allowed.contains($0) ? $0 : "-" })
        return mapped.isEmpty ? "unknown" : mapped
    }
}
