// Nucleic's side of the ContainerSpec reshape (C1 D2, hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md
// §1.4): the SDK spec carries `relayedSockets`, `extensions` and `role`, and every app spec builder
// keeps compiling unchanged through the legacy initializer and accessors here. The legacy init maps
// today's four fields onto the new ones (the two host socket paths onto the guest contract's
// `control`/`proxy` relays, the two provisioning flags onto Nucleic's extension keys) and derives the
// role from Nucleic's naming. Compiled on every platform, like the builders that call it.
import Foundation

extension WorkspaceNaming {
    /// Nucleic's container and VM names: `nucleic-<short>`, `nucleic-scr-…`, `nucleic-control*`,
    /// `nucleic-mac-`/`nucleic-lin-`, each carrying this build's channel suffix. Equal byte for byte
    /// to every name earlier builds produced, so the launch GC still recognizes and keeps existing
    /// containers (pinned by ContainerNamingGoldenTests).
    public static let nucleic = WorkspaceNaming(
        prefix: "nucleic", channelSuffix: ContainerManager.channelSuffix,
        nonReleaseSuffixes: ContainerManager.nonReleaseSuffixes)
}

/// Install the host's `git`/`gh` interceptor shims, the command interceptor and the Codex edit gate
/// into a fresh clone (Nucleic Control containers). The runtime callback URL and token are injected
/// into the exec env by the backend, so the spec only carries the flag. Read by
/// ``NucleicWorkspaceProvisioner``.
public enum InstallGitInterceptor: WorkspaceExtensionKey {
    public static let defaultValue = false
}

/// Install the `cloudflared` client before the turn runs, for a project with "SSH over cloudflared"
/// on. Installed on start rather than baked into the image, so flipping the checkbox reaches the
/// already-built shared control container; a no-op for every project that leaves it off. Read by
/// ``NucleicWorkspaceProvisioner``.
public enum InstallCloudflared: WorkspaceExtensionKey {
    public static let defaultValue = false
}

extension ContainerSpec.RelayedSocket {
    /// The control socket relay (``WorkspaceGuestContract/controlSocketName``) bound at `hostPath`.
    public static func control(hostPath: String) -> Self {
        Self(name: WorkspaceGuestContract.controlSocketName, hostPath: hostPath)
    }

    /// The token-proxy socket relay (``WorkspaceGuestContract/proxySocketName``) bound at `hostPath`.
    public static func proxy(hostPath: String) -> Self {
        Self(name: WorkspaceGuestContract.proxySocketName, hostPath: hostPath)
    }
}

extension WorkspaceExtensions {
    /// Nucleic's provisioning flags as a spec's extensions (``InstallGitInterceptor``,
    /// ``InstallCloudflared``); a flag left off is not stored.
    public static func nucleic(
        installGitInterceptor: Bool = false, installCloudflared: Bool = false
    ) -> WorkspaceExtensions {
        var extensions = WorkspaceExtensions()
        extensions[InstallGitInterceptor.self] = installGitInterceptor
        extensions[InstallCloudflared.self] = installCloudflared
        return extensions
    }
}

extension ContainerSpec {
    /// Nucleic's legacy spec builder: today's fields, mapped onto the reshaped spec. The two socket
    /// paths become the `control` and `proxy` relays of ``WorkspaceGuestContract`` (each only when
    /// set), the two flags become ``InstallGitInterceptor`` and ``InstallCloudflared``, and the role
    /// is what ``WorkspaceNaming/nucleic`` says `name` is (shared control, scratch, or a session's
    /// own).
    ///
    /// Deprecated in C1 D5: every app builder now calls the SDK initializer with `role`,
    /// `relayedSockets` (``RelayedSocket/control(hostPath:)``, ``RelayedSocket/proxy(hostPath:)``)
    /// and `extensions` (``WorkspaceExtensions/nucleic(installGitInterceptor:installCloudflared:)``)
    /// stated. The signature stays frozen for the readers outside D5's scope that still name a
    /// legacy label (the naming golden's pin of this mapping, RegisteredToolListGoldenTests); X1
    /// removes it with them.
    @available(
        *, deprecated,
        message: "Pass role:, relayedSockets: and extensions: to the SDK initializer (C1 D5)")
    public init(
        name: String,
        image: String,
        mounts: [Mount],
        workdir: String,
        env: [String: String],
        idleTimeout: TimeInterval,
        agentHomeStaging: String,
        agentHomeWritable: String,
        installGitInterceptor: Bool = false,
        installCloudflared: Bool = false,
        cpus: Int = ContainerSpec.defaultCPUs,
        memoryGiB: Int = ContainerSpec.defaultMemoryGiB,
        runAsUID: Int? = nil,
        runAsGID: Int? = nil,
        controlSocketHostPath: String? = nil,
        proxySocketHostPath: String? = nil
    ) {
        var relayedSockets: [RelayedSocket] = []
        if let controlSocketHostPath {
            relayedSockets.append(
                RelayedSocket(
                    name: WorkspaceGuestContract.controlSocketName, hostPath: controlSocketHostPath))
        }
        if let proxySocketHostPath {
            relayedSockets.append(
                RelayedSocket(
                    name: WorkspaceGuestContract.proxySocketName, hostPath: proxySocketHostPath))
        }
        var extensions = WorkspaceExtensions()
        extensions[InstallGitInterceptor.self] = installGitInterceptor
        extensions[InstallCloudflared.self] = installCloudflared
        self.init(
            name: name, image: image, mounts: mounts, workdir: workdir, env: env,
            idleTimeout: idleTimeout, agentHomeStaging: agentHomeStaging,
            agentHomeWritable: agentHomeWritable, cpus: cpus, memoryGiB: memoryGiB,
            runAsUID: runAsUID, runAsGID: runAsGID,
            role: WorkspaceNaming.nucleic.containerRole(ofLogicalName: name),
            relayedSockets: relayedSockets, extensions: extensions)
    }

    /// Host path of the per-**container** control socket: the token-multiplexed approval server and
    /// interceptor endpoint the engine relays into the guest over vsock. Set on every session spec
    /// (shared and per-session); `nil` only for agent-created throwaway containers, which run no
    /// control plane.
    public var controlSocketHostPath: String? {
        relayedSocket(named: WorkspaceGuestContract.controlSocketName)?.hostPath
    }

    /// Host path of the per-container Claude token proxy socket, when the host relays one (the
    /// in-guest bridge forwards the guest contract's proxy port to it).
    public var proxySocketHostPath: String? {
        relayedSocket(named: WorkspaceGuestContract.proxySocketName)?.hostPath
    }

    /// Whether a fresh clone gets the git/gh interceptor shims (``InstallGitInterceptor``).
    public var installGitInterceptor: Bool { extensions[InstallGitInterceptor.self] }

    /// Whether the container gets `cloudflared` on start (``InstallCloudflared``).
    public var installCloudflared: Bool { extensions[InstallCloudflared.self] }
}
