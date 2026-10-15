#if os(macOS)
import Foundation
import NucleicMDM

/// Nucleic's side of the macOS base-image port (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
/// §2.3.1): the branding constant (``MacOSBaseImageBranding/nucleic``, in the `NucleicMDM` shim), the
/// user's choices read from ``MacVMSettings``, and the per-base identity file beside each bundle.
///
/// Landed in C1 M1 ahead of its consumer. Today the pipeline still reads settings and the engine's
/// own state directly; M2 turns its files into `MacOSBaseImageBuilder`, which reads only this port,
/// the branding and ``MacOSBaseBuildOptions``. The three answers the engine owns today — the agent
/// password (generated and persisted under the engine's storage root), the host SSH key and the
/// managed-git staging — are injected as closures so M2 can wire them from the engine without
/// duplicating that state here.
public struct NucleicMacOSBaseImageHost: MacOSBaseImageHostPort {
    public typealias CredentialsProvider = @Sendable () async throws -> MacOSBaseGuestCredentials
    public typealias KeysProvider = @Sendable () async -> [String]
    public typealias GitCredentialsProvider = @Sendable () async -> WorkspaceGitCredentials?
    public typealias Presenter = @Sendable (_ name: String, _ visible: Bool, _ reason: String) async
        -> Void

    private let credentials: CredentialsProvider
    private let keys: KeysProvider
    private let git: GitCredentialsProvider
    private let presenter: Presenter

    public init(
        guestCredentials: @escaping CredentialsProvider,
        authorizedKeys: @escaping KeysProvider,
        gitCredentials: @escaping GitCredentialsProvider = { nil },
        presentVM: @escaping Presenter
    ) {
        self.credentials = guestCredentials
        self.keys = authorizedKeys
        self.git = gitCredentials
        self.presenter = presentVM
    }

    public func guestCredentials() async throws -> MacOSBaseGuestCredentials {
        try await credentials()
    }

    public func authorizedKeys() async -> [String] { await keys() }

    /// Settings → "Common packages", installable entries only, in the stored order.
    public func packageSelection() async -> [MacOSBasePackage] {
        MacVMSettings.selectedPackageIDs.compactMap { id in
            guard let package = MacVMPackage.named(id), package.isInstallable,
                let script = package.installScript
            else { return nil }
            return MacOSBasePackage(id: package.id, name: package.name, installScript: script)
        }
    }

    /// Settings → "Included apps" (paths that still exist).
    public func bundledApps() async -> [URL] {
        MacVMSettings.bundledAppPaths.map { URL(fileURLWithPath: $0) }
    }

    public func gitCredentials() async -> WorkspaceGitCredentials? { await git() }

    public func identityStore() -> any MDMIdentityStore { BundleMDMIdentityStore() }

    public func presentVM(_ name: String, visible: Bool, reason: String) async {
        await presenter(name, visible, reason)
    }
}

/// The per-base MDM state the app has always kept: `mdm-state.json` inside the base bundle
/// (``MacVMBundle/mdmStateURL``), 0600, never copied into a clone. Unchanged by the move, so every
/// enrolled base keeps its CA, topic and device identity.
public struct BundleMDMIdentityStore: MDMIdentityStore {
    public init() {}

    public func loadIdentity(forBase base: URL) throws -> Data? {
        let url = MacVMBundle(root: base).mdmStateURL
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    public func storeIdentity(_ state: Data, forBase base: URL) throws {
        let url = MacVMBundle(root: base).mdmStateURL
        try state.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension MacOSBaseBuildOptions {
    /// The options the app's settings ask for right now; read once when a build starts.
    public static func nucleicCurrent() -> MacOSBaseBuildOptions {
        MacOSBaseBuildOptions(
            policyLane: MacVMSettings.policyLane == .mdm ? .mdm : .datastore,
            holdBaseOnMDMFailure: MacVMSettings.holdBaseOnMDMFailure,
            carryForwardAppPaths: MacVMSettings.pendingBaseCarryApps,
            carryForwardPackageIDs: MacVMSettings.pendingBaseCarryPackages)
    }
}
#endif
