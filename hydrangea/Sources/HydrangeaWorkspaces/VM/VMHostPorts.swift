import Foundation

/// The in-guest account a host's VM images are provisioned with (C1 plan §2.3). A host-supplied
/// value: the password stays wherever the host keeps it and is handed over only when a pass needs it
/// (priming `sudo` during a base build, a clean guest shutdown).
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

/// What a VM manager needs from the product that embeds it, beyond ``WorkspaceHostDelegate``
/// (C1 plan §2.3). A separate protocol while the container and VM halves land in different slices;
/// `WorkspaceHost` (D5) folds the two into one delegate.
public protocol VMWorkspaceHostDelegate: WorkspaceHostDelegate {
    /// The guests the host would give up to admit a new boot at the concurrent-guest ceiling. Given
    /// the names currently holding slots, return those whose owning session is finished, stalest
    /// first; an empty result makes the boot wait on the admission queue. A manager with no VM
    /// delegate never evicts: a boot at the ceiling fails at once.
    func rankEvictableVMs(_ occupying: [String]) async -> [String]
}

extension WorkspacePolicy.Capacity {
    /// The ceiling a `guestOS` boot is held to on its own: its per-OS limit, or the all-guests
    /// ceiling for an OS with none.
    public func limit(for guestOS: WorkspaceGuestOS) -> Int {
        maxConcurrentVMsByOS[guestOS] ?? maxConcurrentVMs
    }
}
