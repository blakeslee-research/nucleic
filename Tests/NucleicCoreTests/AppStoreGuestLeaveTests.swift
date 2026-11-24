import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh
@testable import HydrangeaNode
@testable import NucleicCore

/// Tenancy plan §7.1.4, part T-C, T3-11 (owner decision y): leaving the mesh also tombstones every
/// guest pin and closes its connections, which a bare `syncHost.tombstone` would not do; phones
/// stay. On the fixture of `leaveMeshTombstonesAndPurgesWhileMeshIsRunning`, with the pins
/// delivered to `pairedDevices` by the node's own fold and the guest connected over a real
/// `SyncHost` handshake.
@MainActor
@Suite(
    "AppStore leave mesh with guests", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct AppStoreGuestLeaveTests {
    private let tick = Date(timeIntervalSince1970: 1_700_000_000)

    private nonisolated static func isOutcome(_ event: SyncClient.Event) -> Bool {
        if case .ready = event { return true }
        if case .wireError = event { return true }
        if case .closed = event { return true }
        return false
    }

    @Test func leaveMeshTombstonesGuestsAndClosesTheirConnections() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let node = try #require(fixture.store.hydrangeaNode)

        let macID = "leave-member-mac"
        let phoneID = "leave-phone"
        let guestIdentity = DeviceIdentity()
        let guestID = guestIdentity.hostID
        let grant = try GuestGrant.issue(
            to: guestID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: macID, label: "Member Mac", staticPublicKey: Data(macID.utf8),
            scope: .control, pairedAt: tick, kind: .mac))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: guestIdentity.hostID, label: "Headless product",
            staticPublicKey: guestIdentity.staticPublicKey, scope: grant.scopeFloor,
            pairedAt: tick.addingTimeInterval(1), kind: .headless,
            trust: .guest, grant: grant))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: phoneID, label: "iPhone", staticPublicKey: Data(phoneID.utf8),
            scope: .control, pairedAt: tick.addingTimeInterval(2), kind: .iphone))

        // The node's fold, not an assignment: the published pins carry trust (F1).
        _ = await node.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pairedDevices.count == 3
                    && fixture.store.pairedDevices.contains {
                        $0.deviceID == guestID && $0.isGuest
                    }
            }
        })
        #expect(fixture.store.guestPins.map(\.deviceID) == [guestID])

        // The guest is live on this Mac.
        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: guestIdentity,
            hostStaticKey: runtime.identity.staticPublicKey, mode: .reconnect,
            deviceID: guestIdentity.hostID, deviceLabel: "Headless product",
            deviceKind: PeerKind.headless.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        guard case .ready = await recorder.waitFor({ Self.isOutcome($0) }) else {
            Issue.record("the guest was not welcomed")
            await fixture.store.stopSyncServer()
            return
        }
        let host = try #require(fixture.store.syncHost)
        #expect(await hydrangeaEventually {
            await host.connectedDeviceIDs().contains(guestID)
        })

        await fixture.store.leaveMesh()

        #expect(await runtime.pairedStore.isTombstoned(macID))
        #expect(await runtime.pairedStore.isTombstoned(guestID))
        #expect(await !runtime.pairedStore.isTombstoned(phoneID))
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.pairedDevices.map(\.deviceID) == [phoneID] }
        })
        #expect(fixture.store.guestPins.isEmpty)
        // Revoked through the node, so its connection closed (G3), not only its pin.
        #expect(await hydrangeaEventually {
            await recorder.hasBuffered { if case .closed = $0 { true } else { false } }
        })
        #expect(await hydrangeaEventually {
            await !host.connectedDeviceIDs().contains(guestID)
        })
        // G16.
        #expect(fixture.store.meshDiagnostics.events.contains {
            $0.message == "mesh: leaving the mesh tombstoned 1 guest(s)"
        })

        await fixture.store.stopSyncServer()
    }

    /// Owner decision y with a member Mac connected: the guests are revoked first, while the
    /// members are still pinned, so the node's reauthorize closes only the guest's connection, and
    /// the member Mac stays connected long enough to receive the leave. It must receive the roster
    /// that tombstones both the guest (so it revokes this Mac's guest too) and itself (this Mac's
    /// leave). Before the fix the guest revocation ran after the member tombstones, its refresh
    /// closed the member's link, and the gossip reached nobody.
    @Test func leaveMeshGossipsTheGuestAndMemberTombstonesToAConnectedMember() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let node = try #require(fixture.store.hydrangeaNode)
        let host = try #require(fixture.store.syncHost)

        let memberIdentity = DeviceIdentity()
        let memberID = memberIdentity.hostID
        let guestIdentity = DeviceIdentity()
        let guestID = guestIdentity.hostID
        let grant = try GuestGrant.issue(
            to: guestID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: memberID, label: "Member Mac",
            staticPublicKey: memberIdentity.staticPublicKey, scope: .control,
            pairedAt: tick, kind: .mac, capabilities: .hostAndAgents))
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: guestID, label: "Headless product",
            staticPublicKey: guestIdentity.staticPublicKey, scope: grant.scopeFloor,
            pairedAt: tick.addingTimeInterval(1), kind: .headless,
            trust: .guest, grant: grant))
        _ = await node.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run {
                fixture.store.pairedDevices.contains { $0.deviceID == memberID && !$0.isGuest }
                    && fixture.store.pairedDevices.contains { $0.deviceID == guestID && $0.isGuest }
            }
        })

        // The member Mac, connected inbound, and taking roster gossip.
        let (memberChannel, memberServer) = MemoryChannel.pair()
        listener.push(memberServer)
        let member = SyncClient(
            channel: memberChannel, identity: memberIdentity,
            hostStaticKey: runtime.identity.staticPublicKey, mode: .reconnect,
            deviceID: memberID, deviceLabel: "Member Mac",
            deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(
                mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true,
                canEnforceGuests: true))
        let memberEvents = EventRecorder()
        await memberEvents.consume(member.start())
        guard case .ready = await memberEvents.waitFor({ Self.isOutcome($0) }) else {
            Issue.record("the member Mac was not welcomed")
            await fixture.store.stopSyncServer()
            return
        }

        // The guest, connected inbound.
        let (guestChannel, guestServer) = MemoryChannel.pair()
        listener.push(guestServer)
        let guest = SyncClient(
            channel: guestChannel, identity: guestIdentity,
            hostStaticKey: runtime.identity.staticPublicKey, mode: .reconnect,
            deviceID: guestID, deviceLabel: "Headless product",
            deviceKind: PeerKind.headless.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1))
        let guestEvents = EventRecorder()
        await guestEvents.consume(guest.start())
        guard case .ready = await guestEvents.waitFor({ Self.isOutcome($0) }) else {
            Issue.record("the guest was not welcomed")
            await fixture.store.stopSyncServer()
            return
        }
        #expect(await hydrangeaEventually {
            let connected = await host.connectedDeviceIDs()
            return connected.contains(memberID) && connected.contains(guestID)
        })

        await fixture.store.leaveMesh()

        #expect(await runtime.pairedStore.isTombstoned(memberID))
        #expect(await runtime.pairedStore.isTombstoned(guestID))
        // The guest's connection closed (G3).
        #expect(await hydrangeaEventually {
            await guestEvents.hasBuffered { if case .closed = $0 { true } else { false } }
        })
        // The member received the roster that tombstones both the guest and itself.
        #expect(await hydrangeaEventually {
            await memberEvents.hasBuffered { event in
                guard case .meshRoster(let roster) = event else { return false }
                let tombstoned = Set(roster.tombstones.map(\.deviceID))
                return tombstoned.contains(guestID) && tombstoned.contains(memberID)
            }
        })
        // And the guest's tombstone reached it while the member was still pinned (the guest
        // revocation's own gossip), not only in the final roster.
        #expect(await memberEvents.hasBuffered { event in
            guard case .meshRoster(let roster) = event else { return false }
            let tombstoned = Set(roster.tombstones.map(\.deviceID))
            return tombstoned.contains(guestID) && !tombstoned.contains(memberID)
        })

        await member.disconnect()
        await fixture.store.stopSyncServer()
    }

    /// A guest that declares `mac` leaves through the node too: it is kept out of the member set,
    /// whose `syncHost.tombstone` would remove its pin before the node's revoke could reach it.
    @Test func guestDeclaringMacIsRevokedThroughTheNode() async throws {
        let runtime = AppHydrangeaNodeRuntime()
        runtime.installOverride()
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let listener = ManualListener()
        await fixture.store.startSyncServer(additionalListeners: [listener])
        let node = try #require(fixture.store.hydrangeaNode)

        let guestIdentity = DeviceIdentity()
        let grant = try GuestGrant.issue(
            to: guestIdentity.hostID,
            terms: GuestGrantTerms(grants: [.meshView], projects: [GuestGrant.allProjects]),
            revision: 1, grantedAtMilliseconds: 1_000, by: runtime.identity)
        await runtime.pairedStore.upsert(PairedDevice(
            deviceID: guestIdentity.hostID, label: "Not a Mac",
            staticPublicKey: guestIdentity.staticPublicKey, scope: grant.scopeFloor,
            pairedAt: tick, kind: .mac, trust: .guest, grant: grant))
        _ = await node.pairedDevices()
        #expect(await hydrangeaEventually {
            await MainActor.run { fixture.store.guestPins.count == 1 }
        })

        let (clientChannel, serverChannel) = MemoryChannel.pair()
        listener.push(serverChannel)
        let client = SyncClient(
            channel: clientChannel, identity: guestIdentity,
            hostStaticKey: runtime.identity.staticPublicKey, mode: .reconnect,
            deviceID: guestIdentity.hostID, deviceLabel: "Not a Mac",
            deviceKind: PeerKind.mac.rawValue,
            clientCaps: WireClientCapabilities(mesh: 1, canHost: true, canRunAgents: true))
        let recorder = EventRecorder()
        await recorder.consume(client.start())
        guard case .ready = await recorder.waitFor({ Self.isOutcome($0) }) else {
            Issue.record("the guest was not welcomed")
            await fixture.store.stopSyncServer()
            return
        }

        await fixture.store.leaveMesh()

        #expect(await runtime.pairedStore.isTombstoned(guestIdentity.hostID))
        #expect(await hydrangeaEventually {
            await recorder.hasBuffered { if case .closed = $0 { true } else { false } }
        })
        await fixture.store.stopSyncServer()
    }
}
