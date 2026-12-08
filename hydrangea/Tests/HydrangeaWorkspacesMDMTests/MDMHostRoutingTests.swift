import Foundation
import HydrangeaWorkspaces
import HydrangeaWorkspacesMDM
import Testing

/// The pipeline reached through a ``WorkspaceHost`` (C1 M3 routing): the host's branding, or a
/// refusal from a host that builds no macOS base.
@Suite("MDM host routing (C1 M3)")
struct MDMHostRoutingTests {
    private struct NoDelegate: WorkspaceHostDelegate {}

    private struct Host: WorkspaceHost {
        let branding: MacOSBaseImageBranding?
        var naming: WorkspaceNaming {
            WorkspaceNaming(prefix: "acme", channelSuffix: "", nonReleaseSuffixes: [])
        }
        func currentPolicy() -> WorkspacePolicy { WorkspacePolicy() }
        var delegate: any WorkspaceHostDelegate { NoDelegate() }
        var provisioner: (any WorkspaceProvisioner)? { nil }
        var guestContract: WorkspaceGuestContract {
            WorkspaceGuestContract(relayedSockets: [], controlBridgeGuestPath: "/b.js", vmAgentPort: 1)
        }
        var spawnTimeouts: (any ContainerSpawnTimeoutSource)? { nil }
        var macOSBaseImageBranding: MacOSBaseImageBranding? { branding }
    }

    @Test("a host with no branding is refused, not defaulted")
    func noBrandingRefused() {
        #expect(throws: MDMServerController.HostRoutingError.noBaseImageBranding) {
            try MDMServerController.makeFresh(for: Host(branding: nil))
        }
        #expect(throws: MDMServerController.HostRoutingError.noBaseImageBranding) {
            try MDMServerController.loadPersistedState(
                from: URL(fileURLWithPath: "/nonexistent/mdm-state.json"), for: Host(branding: nil))
        }
    }
}
