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
            try await git.checked(["update-ref", branch.ref, incoming, ""], in: repoPath)
            return .created
        }
        if local == incoming { return .unchanged }
        if try await isAncestor(incoming, of: local, in: repoPath) { return .localAhead }
        guard try await isAncestor(local, of: incoming, in: repoPath) else {
            let parked = Self.incomingRefPrefix + Self.refComponent(writer) + "/"
                + Self.shortName(branch.ref)
            try await git.checked(["update-ref", parked, incoming], in: repoPath)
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
        try await git.checked(["update-ref", branch.ref, incoming, local], in: repoPath)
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
        let lastAppliedTree = try await resolve("\(markerRef)^{tree}", in: rootPath)
        let targetIndexTree: String
        if let indexTree = objects.indexTreeSHA {
            targetIndexTree = indexTree
        } else {
            // An unmerged index at capture: stage nothing beyond the tip.
            targetIndexTree = try await treeOf(tip, in: rootPath)
        }

        // The local state, untracked files included and ignored files excluded, as one tree —
        // built in a scratch index so the real one is untouched until the replay commits to it.
        let scratch = try await scratchIndexPath(rootPath)
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
        try await git.checked(["read-tree", head], in: rootPath, env: env)
        try await git.checked(["add", "-A"], in: rootPath, env: env)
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
            let commit = try await git.checked(
                ["commit-tree", localTree, "-p", head, "-m",
                 "Nucleic convergence backup before applying \(pin.sourceDeviceID)'s checkout"],
                in: rootPath)
            let ref = Self.backupRefPrefix + "\(stamp)-" + String(commit.prefix(12))
            try await git.checked(["update-ref", ref, commit], in: rootPath)
            backupRef = ref
        }

        if head != tip {
            // Move the branch without touching files; the two-tree read below carries the working
            // tree from exactly what is on disk to the writer's snapshot.
            try await git.checked(["update-ref", headRef, tip, head], in: rootPath)
        }
        try await git.checked(
            ["read-tree", "-u", "-m", localTree, objects.worktreeTreeSHA], in: rootPath, env: env)
        try await git.checked(["read-tree", targetIndexTree], in: rootPath)
        _ = try? await git.run(["update-index", "-q", "--refresh"], in: rootPath)
        try await recordApplied(objects, tip: tip, markerRef: markerRef, rootPath: rootPath)
        return .replayed(backupRef: backupRef)
    }

    /// The marker the next replay compares against to tell local work from what it applied. A
    /// ref, not memory, so a relaunch does not mistake the last replay for local edits.
    private func recordApplied(
        _ objects: HydrangeaPinnedCheckoutObjects, tip: String, markerRef: String,
        rootPath: String
    ) async throws {
        if try await resolve("\(markerRef)^{tree}", in: rootPath) == objects.worktreeTreeSHA,
            try await laneFloor(markerRef, rootPath) == nil
        {
            return
        }
        let commit = try await git.checked(
            ["commit-tree", objects.worktreeTreeSHA, "-p", tip, "-m", "Nucleic convergence marker"],
            in: rootPath)
        try await git.checked(["update-ref", markerRef, commit], in: rootPath)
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
        defer { try? FileManager.default.removeItem(atPath: scratch) }
        let env = ["GIT_INDEX_FILE": scratch]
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
            try await git.checked(["add", "-A"], in: rootPath, env: env)
        }
        let tree = try await git.checked(["write-tree"], in: rootPath, env: env)
        if tree == existing, try await laneFloor(markerRef, rootPath) == floor { return false }
        var message = "Nucleic convergence marker"
        if let floor { message += "\n\n\(Self.floorKey)\(floor.generation).\(floor.seq)" }
        let commit = try await git.checked(
            ["commit-tree", tree, "-p", head, "-m", message], in: rootPath)
        try await git.checked(["update-ref", markerRef, commit], in: rootPath)
        return true
    }

    private static let floorKey = "lane-floor="

    /// The floor a marker carries, if the root lane stamped one.
    private func laneFloor(_ markerRef: String, _ rootPath: String) async throws -> LaneFloor? {
        let result = try await git.run(["log", "-1", "--format=%B", markerRef, "--"], in: rootPath)
        guard result.ok else { return nil }
        for line in result.stdout.split(separator: "\n") where line.hasPrefix(Self.floorKey) {
            let parts = line.dropFirst(Self.floorKey.count).split(separator: ".")
            if parts.count == 2, let generation = UInt64(parts[0]), let seq = UInt64(parts[1]) {
                return LaneFloor(generation: generation, seq: seq)
            }
        }
        return nil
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

    private func toplevel(_ path: String) async throws -> String {
        try await git.checked(["rev-parse", "--show-toplevel"], in: path)
    }

    private func scratchIndexPath(_ rootPath: String) async throws -> String {
        let path = try await git.checked(
            ["rev-parse", "--path-format=absolute", "--git-path",
             "nucleic-convergence-\(UUID().uuidString).index"],
            in: rootPath)
        return path
    }

    /// `refs/heads/<branch>` → worktree path, for every worktree with a branch checked out.
    private func checkedOutBranches(repoPath: String) async throws -> [String: String] {
        let listing = try await git.checked(["worktree", "list", "--porcelain"], in: repoPath)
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
