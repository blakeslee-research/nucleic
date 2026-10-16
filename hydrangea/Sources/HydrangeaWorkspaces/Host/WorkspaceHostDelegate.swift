import Foundation

/// The decisions and notifications a workspace host needs from the product that embeds it, where a
/// plain value will not do (C1 plan §1.7, §5.4). Later slices add requirements (keep sets, lock
/// identity) with defaults, so an existing conformer keeps compiling. One delegate serves the
/// container and the VM managers of a host (D5 folded the VM half in).
public protocol WorkspaceHostDelegate: Sendable {
    /// A shared control workspace was permanently removed (torn down or recreated; never an idle
    /// stop or an in-place restart), so the host can release what it scoped to it, such as the
    /// endpoint bound to its control socket.
    func sharedWorkspaceRemoved(_ logicalName: String) async

    /// Whether ``rankEvictableVMs(_:)`` is in force. A VM manager hands the ranking to its engine
    /// only once this is true, and asks again before each boot or resume until it is. While it is
    /// false the manager never evicts: a boot at the concurrent-guest ceiling fails at once, as with
    /// no delegate at all.
    var ranksEvictableVMs: Bool { get }

    /// The guests the host would give up to admit a new boot at the concurrent-guest ceiling. Given
    /// the names currently holding slots, return those whose owning session is finished, stalest
    /// first; an empty result makes the boot wait on the admission queue. Consulted only while
    /// ``ranksEvictableVMs`` is true.
    func rankEvictableVMs(_ occupying: [String]) async -> [String]
}

extension WorkspaceHostDelegate {
    public func sharedWorkspaceRemoved(_ logicalName: String) async {}
    public var ranksEvictableVMs: Bool { false }
    public func rankEvictableVMs(_ occupying: [String]) async -> [String] { [] }
}
