import Foundation

/// The switches a host passes with each macOS base build (C1 plan §2.3.1). A value, not a port call:
/// the pipeline reads it once at the start of a build, so a setting changed mid-build does not
/// change the build already running.
public struct MacOSBaseBuildOptions: Sendable, Equatable, Codable {
    /// How the base is granted the privacy (TCC) and notification policy its clones need.
    public enum PolicyLane: String, Sendable, Equatable, Codable, CaseIterable {
        /// Transient SIP-off writes to the policy datastores. Offline and the default.
        case datastore
        /// User-Approved local-MDM enrollment delivering policy profiles.
        case mdm
    }

    public var policyLane: PolicyLane
    /// When a mandatory MDM pass fails, leave its guest running and visible for inspection instead
    /// of powering it off.
    public var holdBaseOnMDMFailure: Bool
    /// App bundle paths recorded from a deleted base, re-installed into its replacement.
    public var carryForwardAppPaths: [String]
    /// Common-package ids recorded from a deleted base, re-installed into its replacement.
    public var carryForwardPackageIDs: [String]

    public init(
        policyLane: PolicyLane = .datastore,
        holdBaseOnMDMFailure: Bool = true,
        carryForwardAppPaths: [String] = [],
        carryForwardPackageIDs: [String] = []
    ) {
        self.policyLane = policyLane
        self.holdBaseOnMDMFailure = holdBaseOnMDMFailure
        self.carryForwardAppPaths = carryForwardAppPaths
        self.carryForwardPackageIDs = carryForwardPackageIDs
    }
}
