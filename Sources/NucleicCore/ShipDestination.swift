import Foundation

/// What shipping a finished chat *does* — the resolved meaning of the Ship control's
/// destination picker (`Session.shipDestination(in:)`).
///
/// Two shapes:
///   • `.merge(branch)` — the historical behavior: squash-merge the chat's branch into a local
///     branch through the merge queue.
///   • `.push` — merge nothing; commit the worktree and push the chat's *own* branch to its
///     default upstream (`origin/<branch>`), so the work is published for CI/review instead of
///     landing in someone's local checkout.
///
/// **Storage.** Both levels of the destination precedence — the per-session override
/// (`Session.shipBranch`, a `String?`) and the project default (`Project.autoShipBranch`, a
/// `GitRef?`) — are branch-name-shaped fields already carried opaquely by SQLite, the sync wire,
/// and the iOS mirror. `.push` therefore rides in those same fields as a reserved token rather
/// than as a parallel flag that could drift out of sync with them. `pushToken` contains `:`,
/// which `git check-ref-format` forbids in a ref name, so it can never collide with a real
/// branch the user might type or pick from the branch list.
public enum ShipDestination: Sendable, Equatable, Hashable {
    /// Squash-merge the chat's branch into this branch.
    case merge(GitRef)
    /// Push the chat's own branch to its default upstream; merge nothing.
    case push

    /// The reserved stored form of `.push`. Not a legal git branch name (`:`), by design.
    public static let pushToken = "nucleic:push"

    /// Decode a stored destination. Anything that isn't the reserved token is a branch name.
    public init(stored: String) {
        self = stored == Self.pushToken ? .push : .merge(GitRef(stored))
    }

    /// The value written back to `Session.shipBranch` / `Project.autoShipBranch`.
    public var stored: String {
        switch self {
        case .push: return Self.pushToken
        case .merge(let ref): return ref.value
        }
    }

    /// The branch this destination merges into, or nil for `.push`. Callers that need a real
    /// branch even in push mode (a PR base, the unmerged-files footprint) use
    /// `Session.shipBaseBranch(in:)`, which skips push tokens at every level of the precedence.
    public var branch: GitRef? {
        switch self {
        case .push: return nil
        case .merge(let ref): return ref
        }
    }

    /// True when this is the push destination.
    public var isPush: Bool { self == .push }
}
