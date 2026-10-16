import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaNode

/// `canServeWorkspaceLeases` on the node path (C5 §2.2 row 1): forced from the node's lease role,
/// and it turns `canServeLiveViews` on with it, since the lease channel is a live view.
@Suite("Workspace lease capability")
struct HydrangeaLeaseCapabilityTests {
    private func capabilities(
        leaseServing: Set<WorkspaceClass>, serving: FakeLeaseServing?
    ) async throws -> WireCapabilities {
        let mesh = try await LeaseTestMesh.make(
            leaseServing: leaseServing, serving: serving, hostServesLiveViews: false)
        defer { Task { await mesh.stop() } }
        return await mesh.adapter.capabilities
    }

    @Test("Serving a class with a serving delegate advertises leases and live views")
    func servedAdvertisesBoth() async throws {
        let caps = try await capabilities(leaseServing: [.linuxVM], serving: FakeLeaseServing())
        #expect(caps.canServeWorkspaceLeases)
        #expect(caps.canServeLiveViews)
    }

    @Test("Off by default: no class, no delegate, or only host advertises neither")
    func offAdvertisesNeither() async throws {
        let cases: [(Set<WorkspaceClass>, FakeLeaseServing?)] = [
            ([], FakeLeaseServing()),
            ([.linuxVM], nil),
            ([.host], FakeLeaseServing()),
        ]
        for (classes, serving) in cases {
            let caps = try await capabilities(leaseServing: classes, serving: serving)
            #expect(caps.canServeWorkspaceLeases == false)
            #expect(caps.canServeLiveViews == false)
        }
    }

    @Test("The overlay carries the bit, and the Welcome key stays off while false")
    func overlayCarriesTheBit() throws {
        let base = WireCapabilities(canModifyToolInput: true, allowAlwaysScopes: [])
        let on = base.replacingNodeCapabilities(
            directPathEnabled: false, transferEnabled: true, leasesServed: true)
        #expect(on.canServeWorkspaceLeases)
        let off = base.replacingNodeCapabilities(directPathEnabled: false, transferEnabled: true)
        #expect(off.canServeWorkspaceLeases == false)
        let json = String(decoding: try JSONEncoder().encode(off), as: UTF8.self)
        #expect(!json.contains("canServeWorkspaceLeases"))
    }
}
