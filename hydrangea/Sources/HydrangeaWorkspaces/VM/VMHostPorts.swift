import Foundation

/// The in-guest account a host's VM images are provisioned with (C1 plan §2.3). A host-supplied
/// value: the password stays wherever the host keeps it and is handed over only when a pass needs it
/// (priming `sudo` during a base build, a clean guest shutdown). The macOS base-image port uses the
/// same value as `MacOSBaseGuestCredentials` (C1 M2).
public struct VMGuestCredentials: Sendable, Equatable {
    /// The account execs run as inside the guest.
    public var user: String
    /// The account's password; `nil` when the host has none stored (a base that was never built).
    public var password: String?

    public init(user: String, password: String? = nil) {
        self.user = user
        self.password = password
    }
}

// D3's separate `VMWorkspaceHostDelegate` folded into ``WorkspaceHostDelegate`` in D5: one delegate
// per host serves both managers, and its `ranksEvictableVMs` says whether the eviction ranking is in
// force.

extension WorkspacePolicy.Capacity {
    /// The ceiling a `guestOS` boot is held to on its own: its per-OS limit, or the all-guests
    /// ceiling for an OS with none.
    public func limit(for guestOS: WorkspaceGuestOS) -> Int {
        maxConcurrentVMsByOS[guestOS] ?? maxConcurrentVMs
    }
}
