#if os(macOS)
import Foundation
import HydrangeaCore
import NucleicMDM

/// Nucleic's side of the macOS base-image port (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
/// §2.3.1): the branding constant (``MacOSBaseImageBranding/nucleic``, in the `NucleicMDM` shim), the
/// user's choices read from ``MacVMSettings``, and the per-base identity file beside each bundle.
///
/// The three answers the engine owns — the agent password (generated and persisted under the
/// engine's storage root), the host SSH keys and the managed-git staging — and `presentVM` are
/// injected as closures; ``MacVMEngine/baseImageHost`` wires them to the engine (C1 M2), so no state
/// is duplicated here. M3 moves the pipeline into the SDK as `MacOSBaseImageBuilder`, which reads only
/// this port, ``MacVMEngine/baseImageBranding`` and ``MacOSBaseBuildOptions``.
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

extension MacVMEngine {
    /// The strings every base this engine builds is given (C1 M2). The pipeline passes this value
    /// explicitly to everything that writes a product string — the MDM controller, the staged artifact
    /// names, the minimal-agent bootstrap, the package installer, the approval loop's recognizers —
    /// so M3 can replace it with the builder's stored branding. Pinned by
    /// `hydrangea/fixtures/macos-base/v1` (`MacOSBaseImageGoldenTests`).
    public static let baseImageBranding = MacOSBaseImageBranding.nucleic

    /// This engine's answers to the base-image port: the account from
    /// ``Configuration/guestCredentials`` with the engine's resolved agent password, no SSH keys (the
    /// control plane is vsock), the Managed Git files staged the way ``gitCredentialEnv(name:)`` stages
    /// them, and the base surfaces' observer window (or a computer-use VM's operator-assist viewer)
    /// for `presentVM`.
    public nonisolated var baseImageHost: NucleicMacOSBaseImageHost {
        NucleicMacOSBaseImageHost(
            guestCredentials: { [self] in
                let account = configuration.guestCredentials()
                return MacOSBaseGuestCredentials(
                    user: account.user, password: try await resolveAgentPassword())
            },
            authorizedKeys: { [] },
            gitCredentials: { Self.stagedGitCredentials() },
            presentVM: { [self] name, visible, _ in
                await presentBaseImageVM(name, visible: visible)
            })
    }

    /// Show or hide `name` for a person: a computer-use session VM through its operator-assist viewer,
    /// a base-maintenance guest (provisioning, the MDM approval) through its observer window.
    func presentBaseImageVM(_ name: String, visible: Bool) async {
        if hasComputerSurface(name) {
            await presentOperatorAssist(name: name, visible: visible)
        } else {
            await surfaceHost?.setObserverVisible(name: name, visible: visible)
        }
    }

    /// The Managed Git files and environment for a guest, staged on the host exactly as
    /// ``gitCredentialEnv(name:)`` stages them before shipping them in, or `nil` when Managed Git is
    /// off or stages nothing.
    nonisolated static func stagedGitCredentials(
        config: GitHubCredentialConfig = .current()
    ) -> WorkspaceGitCredentials? {
        guard config.isActive else { return nil }
        let stage = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("nucleic-vmgit-\(UUID().uuidString)")
        try? SecretFile.createDirectory(at: URL(fileURLWithPath: stage, isDirectory: true))
        defer { try? FileManager.default.removeItem(atPath: stage) }

        let env = GitHubCredentialProvisioner.provision(
            config, hostHomeDir: stage, containerHomeDir: guestGitHome)
        guard !env.isEmpty else { return nil }

        let fm = FileManager.default
        guard let walker = fm.enumerator(atPath: stage) else { return nil }
        var files: [WorkspaceGitCredentials.File] = []
        for case let relative as String in walker {
            let hostPath = (stage as NSString).appendingPathComponent(relative)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: hostPath, isDirectory: &isDir) else { return nil }
            if isDir.boolValue { continue }
            guard let contents = fm.contents(atPath: hostPath) else { return nil }
            files.append(WorkspaceGitCredentials.File(
                relativePath: relative, contents: contents,
                mode: fm.isExecutableFile(atPath: hostPath) ? 0o700 : 0o600))
        }
        return WorkspaceGitCredentials(guestDirectory: guestGitHome, files: files, environment: env)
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
