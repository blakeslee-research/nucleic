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

    @Test("a fresh controller takes the host's branding")
    func freshTakesHostBranding() throws {
        let controller = try MDMServerController.makeFresh(for: Host(branding: .testFixture))
        #expect(controller.branding == .testFixture)
        #expect(controller.config.serverDNSName == MacOSBaseImageBranding.testFixture.mdmServerDNSName)
    }

    @Test("a persisted controller reloads with the host's branding")
    func persistedTakesHostBranding() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mdm-host-routing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("mdm-state.json")
        let original = try MDMServerController.makeFresh(branding: .testFixture)
        try original.writePersistedState(to: url)
        let loaded = try MDMServerController.loadPersistedState(
            from: url, for: Host(branding: .testFixture))
        #expect(loaded.branding == .testFixture)
        #expect(loaded.config == original.config)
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
