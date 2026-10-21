import Foundation
import HydrangeaPluginACP
import HydrangeaPluginClaude
import HydrangeaPluginCodex
import HydrangeaPluginGrok
import HydrangeaPluginKit
import HydrangeaProtocol
import HydrangeaRuntime
import HydrangeaToolServer
import HydrangeaWorkspaceRuntime

/// C5 P11 composition. This is deliberately separate from the daemon's credential/login code.
/// Install it on WorkspaceLeaseServer.configureRuns before enabling run leases.
public struct HydrangeadRunLeaseFactory: WorkspaceRunBackendFactory {
    public let host: HydrangeadBackendHostFactory
    public let settings: HydrangeadConfiguration.Plugins
    public let guestBridgePort: UInt16
    public init(host: HydrangeadBackendHostFactory,
                settings: HydrangeadConfiguration.Plugins = .init(), guestBridgePort: UInt16) {
        self.host = host; self.settings = settings; self.guestBridgePort = guestBridgePort
    }
    public func makeBackend(_ backend: BackendID, lease: WorkspaceLease,
                            specification: WorkspaceSpec,
                            workspaces: any HydrangeaWorkspaceExecPort, peer: RunLeasePeer)
        async throws -> any AgentBackend {
        guard case .container(let container) = specification,
              let control = container.relayedSocket(named: WorkspaceGuestContract.controlSocketName)
        else { throw WorkspaceExecError.noControlChannel(specification.workspaceClass) }
        let endpoint = RunLeaseToolEndpoint(peer: peer, unixSocket: control.hostPath,
                                             guestPort: guestBridgePort)
        let agent = host.agentHost(for: lease.owner, backend: backend).leasingRun(
            session: lease.owner, backend: backend,
            workspaces: HydrangeadCredentialWorkspaces(inner: workspaces, credentials: host.credentials, backend: backend),
            endpoint: endpoint, peer: peer)
        switch backend {
        case .claudeCode:
            var c = ClaudeCodeBackend.Configuration()
            c.executable = settings.executables[backend.rawValue] ?? c.executable
            return ClaudeCodeBackend(configuration: c, backendHost: agent, hostData: ClaudeHostData())
        case .codexExec:
            var c = CodexExecBackend.Configuration()
            c.executable = settings.executables[backend.rawValue] ?? c.executable
            return CodexExecBackend(configuration: c, backendHost: agent, hostData: CodexHostData())
        case .codex:
            var c = CodexAppServerBackend.Configuration()
            c.executable = settings.executables[backend.rawValue] ?? c.executable
            return CodexAppServerBackend(configuration: c, backendHost: agent, hostData: CodexHostData())
        case .grok:
            var c = GrokBuildBackend.Configuration()
            c.executable = settings.executables[backend.rawValue] ?? c.executable
            return GrokBuildBackend(configuration: c, backendHost: agent, hostData: GrokHostData())
        default:
            let profile = ACPAgent.all.first { $0.backend == backend }
                ?? ACPAgent.custom(executable: settings.acp.executable, arguments: settings.acp.arguments)
            return ACPBackend(configuration: .init(agent: profile, executable: settings.executables[backend.rawValue]),
                              backendHost: agent, hostData: ACPHostData())
        }
    }
}

extension HydrangeadBackendHostFactory {
    /// Explicit composition seam: no session controller or durable grantor transcript is created.
    public func configureRunLeases(on server: WorkspaceLeaseServer,
                                    settings: HydrangeadConfiguration.Plugins = .init(),
                                    guestBridgePort: UInt16) async {
        await server.configureRuns(HydrangeadRunLeaseFactory(
            host: self, settings: settings, guestBridgePort: guestBridgePort))
    }
}
