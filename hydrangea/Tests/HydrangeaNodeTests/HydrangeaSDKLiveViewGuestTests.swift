import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaMesh
@testable import HydrangeaNode

/// T3 (tenancy plan §7.1.2 table D, part T-B): SDK live views are deny-by-default for a guest.
/// Driven through the production path a connection uses: a started node's committed server, its
/// real `HydrangeaServerBridgeAdapter`, and a `LiveViewMux` whose opener is the adapter, exactly as
/// `ConnectionHandler.makeLiveViewMux` wires it. Trust is never on the request: the node resolves
/// the pin by device ID from its committed store. These are the regression tests gateway §6.8 (e)
/// asks for.
@Suite("T3: SDK live views refuse guests", .serialized)
struct HydrangeaSDKLiveViewGuestTests {
    /// The four SDK namespaces the node serves, and one it does not.
    static let namespaces = [
        WorkspaceLeaseChannel.namespace,
        HydrangeaRetentionRootsChannel.namespace,
        SharedProjectSettingsChannel.namespace,
        SharedPreferencesChannel.namespace,
        "org.hydrangea.not-a-view",
    ]

    @Test("A guest at control holding mesh.dispatch is forbidden at every SDK namespace")
    func guestIsForbiddenAtEverySDKNamespace() async throws {
        let fixture = try await SDKGuestFixture.start()

        for guest in [fixture.guestDeclaringMac, fixture.headlessGuest] {
            for namespace in Self.namespaces {
                let reason = await fixture.openReason(namespace, as: guest)
                #expect(reason == .forbidden, "\(guest.kind.rawValue) guest at \(namespace)")
            }
        }
        // G2, verb `view <namespace>`, on the node's diagnostics log.
        let log = await fixture.node.diagnostics.logSnapshot().map(\.message)
        for guest in [fixture.guestDeclaringMac, fixture.headlessGuest] {
            for namespace in Self.namespaces {
                #expect(log.contains(
                    "mesh: guest \(guest.deviceID.prefix(8)) refused view \(namespace): "
                        + "no live view is served to guests on this build"))
            }
        }
        await fixture.node.stop()
    }

    @Test("A member at the same scope still reaches each SDK producer")
    func memberStillReachesEachProducer() async throws {
        let fixture = try await SDKGuestFixture.start()
        // The node test host serves no leases and has no convergence delegate, and the request
        // carries no retention params, so each producer answers with its own refusal. None of
        // them is the guest's `.forbidden`: the member got past the guest check and the floor.
        #expect(await fixture.openReason(WorkspaceLeaseChannel.namespace, as: fixture.member)
            == .unsupported)
        #expect(await fixture.openReason(
            HydrangeaRetentionRootsChannel.namespace, as: fixture.member) == .error)
        #expect(await fixture.openReason(SharedProjectSettingsChannel.namespace, as: fixture.member)
            == .unsupported)
        #expect(await fixture.openReason(SharedPreferencesChannel.namespace, as: fixture.member)
            == .unsupported)
        #expect(await fixture.openReason("org.hydrangea.not-a-view", as: fixture.member)
            == .unsupported)
        let log = await fixture.node.diagnostics.logSnapshot().map(\.message)
        #expect(!log.contains { $0.contains("mesh: guest \(fixture.member.deviceID.prefix(8))") })
        await fixture.node.stop()
    }

    @Test("A guest is refused at an app namespace too, before the host is asked")
    func guestIsRefusedAtAnAppNamespace() async throws {
        let fixture = try await SDKGuestFixture.start()
        #expect(await fixture.openReason("com.nucleic.view.terminal", as: fixture.guestDeclaringMac)
            == .forbidden)
        // A member reaches the host bridge, which serves no live views here.
        #expect(await fixture.openReason("com.nucleic.view.terminal", as: fixture.member)
            != .forbidden)
        await fixture.node.stop()
    }

    @Test("The node's projection of a guest declaring mac keeps its trust, so kind alone opens nothing")
    func guestDeclaringMacIsProjectedAsAGuest() async throws {
        let fixture = try await SDKGuestFixture.start()
        // What the S2 and S3 environments' `peerKind` closures read: the node's paired devices.
        // The pin declares `mac`, which the producers' own check would admit; the closure answers
        // nil for it because the projection carries the trust.
        let pins = await fixture.node.pairedDevices()
        let macGuest = try #require(pins.first { $0.deviceID == fixture.guestDeclaringMac.deviceID })
        #expect(macGuest.isGuest)
        #expect(macGuest.kind == .mac)
        #expect(await fixture.openReason(
            SharedProjectSettingsChannel.namespace, as: fixture.guestDeclaringMac) == .forbidden)
        #expect(await fixture.openReason(
            SharedPreferencesChannel.namespace, as: fixture.guestDeclaringMac) == .forbidden)
        await fixture.node.stop()
    }
}

// MARK: - Fixture

/// A started node with three pins in its committed store: a guest declaring `mac` and a `headless`
/// guest, both pinned at `control` with a verified `mesh.dispatch` grant (the strongest T3 guest),
/// and a member Mac at the same scope.
struct SDKGuestFixture: Sendable {
    let runtime: NodeTestRuntime
    let node: HydrangeaNode
    let adapter: HydrangeaServerBridgeAdapter
    let guestDeclaringMac: PairedDevice
    let headlessGuest: PairedDevice
    let member: PairedDevice

    static func start(
        dispatchDelegate: (any HydrangeaDispatchDelegate)? = nil
    ) async throws -> SDKGuestFixture {
        let runtime = NodeTestRuntime(dispatchDelegate: dispatchDelegate)
        let node = runtime.makeNode(enabled: [.lan])
        await node.start()
        let granter = DeviceIdentity()
        let guestDeclaringMac = try guestPin(
            id: "guestmac-0000-0000", kind: .mac,
            grants: [.meshDispatch, .meshView], granter: granter)
        let headlessGuest = try guestPin(
            id: "guesthdl-0000-0000", kind: .headless,
            grants: [.meshDispatch, .meshView], granter: granter)
        let member = nodeTestDevice(id: "membermac-000-0000")
        let store = runtime.store(generation: 1)
        for pin in [guestDeclaringMac, headlessGuest, member] { await store.upsert(pin) }
        await runtime.bridge(generation: 1).meshPeersChanged()
        return SDKGuestFixture(
            runtime: runtime, node: node, adapter: runtime.bridge(generation: 1),
            guestDeclaringMac: guestDeclaringMac, headlessGuest: headlessGuest, member: member)
    }

    static func guestPin(
        id: String, kind: PeerKind, grants: [DeviceGrant], granter: DeviceIdentity
    ) throws -> PairedDevice {
        let grant = try GuestGrant.issue(
            to: id,
            terms: GuestGrantTerms(grants: grants, projects: [GuestGrant.allProjects]),
            revision: 1,
            grantedAtMilliseconds: 1_704_164_645_000,
            by: granter)
        return PairedDevice(
            deviceID: id, label: id,
            staticPublicKey: Data(repeating: UInt8(truncatingIfNeeded: id.utf8.count), count: 32),
            scope: grant.scopeFloor,
            pairedAt: Date(timeIntervalSince1970: 1_704_164_645),
            kind: kind, capabilities: .hostAndAgents,
            trust: .guest, grant: grant)
    }

    /// Opens `namespace` as `pin` through a mux whose opener is the adapter, and returns the
    /// reason the view closed with; nil when it stayed open for two seconds.
    func openReason(_ namespace: String, as pin: PairedDevice) async -> LiveViewCloseReason? {
        let replies = SDKGuestReplies()
        let adapter = self.adapter
        let mux = LiveViewMux(
            peer: SyncAppMessagePeer(
                deviceID: pin.deviceID, deviceName: pin.label, grantedScope: pin.scope),
            transport: { nil },
            opener: { request, sink in try await adapter.openLiveView(request, sink: sink) },
            send: { message in await replies.record(message) })
        let viewID = "view-\(UUID().uuidString.prefix(8))"
        mux.open(LiveViewOpen(viewID: viewID, namespace: namespace))
        _ = await nodeTestEventually(timeout: .seconds(2)) {
            await replies.closeReason(viewID) != nil
        }
        let reason = await replies.closeReason(viewID)
        mux.shutdown()
        return reason
    }
}

actor SDKGuestReplies {
    private var messages: [HostMsg] = []
    func record(_ message: HostMsg) { messages.append(message) }
    func contains(_ message: HostMsg) -> Bool { messages.contains(message) }
    func closeReason(_ viewID: String) -> LiveViewCloseReason? {
        for message in messages {
            if case .viewClosed(let closed) = message, closed.viewID == viewID {
                return closed.reason
            }
        }
        return nil
    }
}
