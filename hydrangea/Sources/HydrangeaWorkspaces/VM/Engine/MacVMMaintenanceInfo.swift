import Foundation

/// A **system-managed** base-image VM the engine has booted for maintenance right now — currently the
/// brief boot that injects user apps into the golden base without a full rebuild
/// (`installAppsIntoBase(appPaths:)`). Surfaced to a host's VM list so a running base is visible
/// alongside the per-session guests, with a short `activity` note explaining what it's doing. `nil` in
/// the steady state (no base maintenance in flight).
public struct MacVMMaintenanceInfo: Sendable, Equatable {
    /// The opaque name the row keys on (its tooltip); not a per-session clone name.
    public let name: String
    /// Which base this is (macOS vs. Linux), for the row's OS subtext.
    public let os: WorkspaceGuestOS
    /// Short human note for the row's subtext, e.g. "Starting…" then "Installing apps…".
    public let activity: String
    /// The guest is still coming up (drives the amber "booting" dot before it's reachable).
    public let booting: Bool

    public init(name: String, os: WorkspaceGuestOS, activity: String, booting: Bool) {
        self.name = name
        self.os = os
        self.activity = activity
        self.booting = booting
    }
}
