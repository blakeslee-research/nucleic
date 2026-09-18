import Foundation

/// Per-worktree Git directory resolution and in-progress multi-step operation state, answered with
/// plain file reads rather than `git rev-parse`.
///
/// Two callers need exactly this and must not disagree: lock release asks it for every holder on
/// every reconcile pass (a subprocess per holder per tick is real cost on a path that otherwise
/// usually spawns nothing), and the Hydrangea root-checkout capture barrier asks it before it will
/// treat a working tree as a faithful snapshot subject. Both also need the *per-worktree* Git
/// directory: a linked worktree's `.git` is a FILE containing `gitdir: <path>`, and that directory
/// — not the shared repository root — is where its in-progress state lives. Assuming `.git` is a
/// directory silently reports "settled" for every linked worktree, which is the fail-open shape
/// this type exists to remove.
///
/// Foundation only, deliberately: the standalone Hydrangea package compiles it unchanged.
public enum HydrangeaGitWorktreeStateProbe {
    /// A multi-step Git operation in flight in a worktree. While one is running the working tree
    /// is *not* authoritative — a rebase checks the target out before replaying, so mid-flight
    /// every path the session changed transiently matches the parent.
    public enum Operation: String, Sendable, Equatable, CaseIterable {
        case rebase
        case merge
        case cherryPick = "cherry-pick"
        case revert
        case bisect
    }

    /// Marker files checked in order; the first hit wins. Order is load-bearing for the compound
    /// states: an interactive rebase that stops on a conflict leaves both `rebase-merge` and
    /// `MERGE_HEAD`, and it is a rebase.
    private static let markers: [(file: String, operation: Operation)] = [
        ("rebase-merge", .rebase),
        ("rebase-apply", .rebase),
        ("MERGE_HEAD", .merge),
        ("CHERRY_PICK_HEAD", .cherryPick),
        ("REVERT_HEAD", .revert),
        // `git bisect` leaves no *_HEAD: it records its state in BISECT_LOG plus the BISECT_START
        // marker, and it detaches HEAD onto a commit it chose. A capture taken mid-bisect would
        // record an arbitrary probe point as the user's work.
        ("BISECT_LOG", .bisect),
        ("BISECT_START", .bisect),
    ]

    /// The worktree's own Git directory, resolving the `gitdir:` pointer file that a linked
    /// worktree carries. Returns nil when `worktreePath` has no `.git` entry at all.
    public static func gitDirectory(ofWorktree worktreePath: String) -> String? {
        let dotGit = (worktreePath as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit, isDirectory: &isDirectory) else {
            return nil
        }
        guard !isDirectory.boolValue else { return dotGit }
        guard let contents = try? String(contentsOfFile: dotGit, encoding: .utf8),
            let line = contents.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") })
        else { return nil }
        let pointer = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !pointer.isEmpty else { return nil }
        return pointer.hasPrefix("/")
            ? pointer
            : (worktreePath as NSString).appendingPathComponent(pointer)
    }

    /// The operation in flight in an already-resolved Git directory.
    public static func operationInProgress(atGitDirectory gitDirectory: String) -> Operation? {
        guard !gitDirectory.isEmpty else { return nil }
        for marker in markers
        where FileManager.default.fileExists(
            atPath: (gitDirectory as NSString).appendingPathComponent(marker.file)) {
            return marker.operation
        }
        return nil
    }

    /// The operation in flight in `worktreePath`, or nil when the tree is settled (which includes
    /// a path that is not a worktree at all — callers that must distinguish those ask
    /// `gitDirectory(ofWorktree:)` first).
    public static func operationInProgress(ofWorktree worktreePath: String) -> Operation? {
        guard let gitDirectory = gitDirectory(ofWorktree: worktreePath) else { return nil }
        return operationInProgress(atGitDirectory: gitDirectory)
    }
}
