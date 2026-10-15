import Foundation

/// The decisions and notifications a workspace host needs from the product that embeds it, where a
/// plain value will not do (C1 plan §1.7, §5.4). Later slices add requirements (eviction ranking,
/// keep sets, lock identity) with defaults, so an existing conformer keeps compiling.
public protocol WorkspaceHostDelegate: Sendable {
    /// A shared control workspace was permanently removed (torn down or recreated; never an idle
    /// stop or an in-place restart), so the host can release what it scoped to it, such as the
    /// endpoint bound to its control socket.
    func sharedWorkspaceRemoved(_ logicalName: String) async
}

extension WorkspaceHostDelegate {
    public func sharedWorkspaceRemoved(_ logicalName: String) async {}
}
