import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Tenancy plan §7.1 (F3, table C, T3-9): `SyncHost.reauthorizeGuests()` re-reads each registered connection's pin and
/// closes a guest's connection when the pin is gone, is a guest without a grant naming it, or carries another grant revision
/// than its `Welcome` did; a member's connection survives a guest's revision and its own tombstone, and closes when its
/// pin becomes a guest or carries another key. Driven through a real `SyncHost`,
/// `ConnectionHandler` and `SyncClient`.
@Suite struct GuestReauthorizeTests {
    private func connected(_ fixture: GuestMeshFixture, _ deviceID: String) async -> Bool {
        await fixture.host.connectedDeviceIDs().contains(deviceID)
    }

    /// Polls until `deviceID` has no connection to the host.
    private func waitForClose(_ fixture: GuestMeshFixture, _ deviceID: String) async -> Bool {
        let gone = await poll {
            await fixture.host.hasConnection(deviceID: deviceID) ? [] : [true]
        }
        return gone.first == true
    }

    private func closedLine(_ deviceID: String, _ reason: String) -> [String] {
        GuestMeshFixture.logLines(
            "mesh: guest \(GuestMeshFixture.short(deviceID)) connection closed: \(reason)")
    }

    @Test func revokedGuestIsClosed() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)  // registered: the message loop runs
        #expect(await connected(fixture, guest.hostID))

        await fixture.host.tombstone(deviceID: guest.hostID)
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, guest.hostID))
        #expect(closedLine(guest.hostID, "revoked").count == 1)

        // Its redial is refused: the pin is gone (the host refuses before a session exists, so it
        // can only close).
        let redial = await fixture.connect(guest)
        #expect(redial.welcome == nil)
        #expect(!(await connected(fixture, guest.hostID)))
        await fixture.host.stop()
    }

    @Test func grantRevisionClosesTheGuestWhichLearnsItOnReconnect() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinGuest(guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        let connection = await fixture.connect(guest)
        #expect(connection.welcome?.grant?.revision == 1)
        await GuestMeshFixture.barrier(connection)

        let revised = try await fixture.pinGuest(
            guest, grants: [.meshView, .meshDispatch], projects: [GuestMeshFixture.grantedKey],
            revision: 2)
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, guest.hostID))
        #expect(closedLine(guest.hostID, "grant revised r1 to r2").count == 1)

        let again = await fixture.connect(guest)
        #expect(again.welcome?.grant == revised)
        #expect(again.welcome?.grantedScope == .control)
        await GuestMeshFixture.barrier(again)
        // Reauthorizing again changes nothing for the reconnected guest (idempotent).
        await fixture.host.reauthorizeGuests()
        #expect(await connected(fixture, guest.hostID))
        await again.client.disconnect()
        await fixture.host.stop()
    }

    @Test func grantlessGuestPinIsClosed() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)

        await fixture.store.upsert(GuestMeshFixture.pin(
            guest, kind: .mac, trust: .guest, grant: nil, scope: .view))
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, guest.hostID))
        #expect(closedLine(guest.hostID, "no verified grant").count == 1)
        await fixture.host.stop()
    }

    /// A member's connection survives a guest's revision; only the guest's closes.
    @Test func memberSurvivesAGuestsRevision() async throws {
        let fixture = try await GuestMeshFixture.make()
        let guest = DeviceIdentity()
        let member = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        await fixture.pinMember(member)
        let guestConnection = await fixture.connect(guest)
        let memberConnection = await fixture.connect(member)
        _ = try #require(guestConnection.welcome)
        _ = try #require(memberConnection.welcome)
        await GuestMeshFixture.barrier(guestConnection)
        await GuestMeshFixture.barrier(memberConnection)

        try await fixture.pinGuest(
            guest, grants: [.meshView], projects: [GuestMeshFixture.grantedKey], revision: 2)
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, guest.hostID))
        #expect(await connected(fixture, member.hostID))
        await memberConnection.client.disconnect()
        await fixture.host.stop()
    }

    /// T3-9: a connection welcomed as a member whose pin has become a guest counts as a revision change (r0).
    @Test func memberWhosePinBecameAGuestIsClosed() async throws {
        let fixture = try await GuestMeshFixture.make()
        let device = DeviceIdentity()
        await fixture.pinMember(device)
        let connection = await fixture.connect(device)
        #expect(connection.welcome?.grant == nil)
        await GuestMeshFixture.barrier(connection)

        try await fixture.pinGuest(device, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, device.hostID))
        #expect(closedLine(device.hostID, "grant revised r0 to r1").count == 1)
        await fixture.host.stop()
    }

    /// A connection welcomed as a member is not closed merely because its pin is gone (tombstoned). As before T3, it
    /// stays open until the peer disconnects, so the roster carrying the tombstone can still be gossiped to it: the mesh
    /// leave (`AppStore.leaveMesh` tombstones the members, then gossips) depends on that. Changed in the T3 build-and-test
    /// pass (2026-11-12): this test used to expect the revoked member to be closed, which contradicted pre-T3 behaviour.
    @Test func revokedMemberStaysOpenAndStillReceivesTheRoster() async throws {
        let fixture = try await GuestMeshFixture.make()
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)

        await fixture.host.tombstone(deviceID: member.hostID)
        await fixture.host.reauthorizeGuests()
        // Still connected after a full round trip on the connection.
        await GuestMeshFixture.barrier(connection)
        #expect(await connected(fixture, member.hostID))
        #expect(GuestMeshFixture.logLines(
            "mesh: \(GuestMeshFixture.short(member.hostID)) connection closed: revoked").isEmpty)

        // The roster carrying its own tombstone still reaches it.
        let memberID = member.hostID
        await fixture.host.broadcastMeshRoster(await fixture.host.meshRoster())
        let event = await connection.recorder.waitFor { event in
            guard case .meshRoster(let roster) = event else { return false }
            return roster.tombstones.contains { $0.deviceID == memberID }
        }
        guard case .meshRoster(let roster) = event else {
            Issue.record("expected a roster")
            return
        }
        #expect(roster.tombstones.map(\.deviceID).contains(memberID))
        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// A connection welcomed as a member whose pin now carries another static key is closed, with the member line.
    @Test func memberWhosePinChangedKeyIsClosed() async throws {
        let fixture = try await GuestMeshFixture.make()
        let member = DeviceIdentity()
        await fixture.pinMember(member)
        let connection = await fixture.connect(member)
        _ = try #require(connection.welcome)
        await GuestMeshFixture.barrier(connection)

        let other = DeviceIdentity()
        await fixture.store.upsert(PairedDevice(
            deviceID: member.hostID, label: "Agent", staticPublicKey: other.staticPublicKey,
            signingPublicKey: other.signingPublicKey, scope: .control,
            pairedAt: Date(timeIntervalSince1970: 2_000), kind: .mac, capabilities: .hostAndAgents))
        await fixture.host.reauthorizeGuests()
        #expect(await waitForClose(fixture, member.hostID))
        #expect(GuestMeshFixture.logLines(
            "mesh: \(GuestMeshFixture.short(member.hostID)) connection closed: revoked").count == 1)
        await fixture.host.stop()
    }

    /// A store that drops one device's pin right after the hello path refreshes it: a revocation landing between the
    /// handler's pin read and its registration, which `reauthorizeGuests()` cannot see.
    private actor RevokingStore: PairedDeviceStore {
        private let inner = InMemoryPairedDeviceStore()
        private var revokeOnUpsert: String?

        func armRevocation(of deviceID: String) { revokeOnUpsert = deviceID }

        func device(_ id: String) async -> PairedDevice? { await inner.device(id) }
        func all() async -> [PairedDevice] { await inner.all() }
        func upsert(_ device: PairedDevice) async {
            await inner.upsert(device)
            if device.deviceID == revokeOnUpsert {
                revokeOnUpsert = nil
                await inner.remove(device.deviceID)
            }
        }
        func remove(_ id: String) async { await inner.remove(id) }
        func tombstones() async -> [MeshTombstone] { await inner.tombstones() }
        func tombstone(_ t: MeshTombstone) async { await inner.tombstone(t) }
        func removeTombstone(_ id: String) async { await inner.removeTombstone(id) }
        func isTombstoned(_ id: String) async -> Bool { await inner.isTombstoned(id) }
    }

    /// Critic, table C: a guest revoked while its handler awaits `register` is closed once registration returns (G3),
    /// although its `Welcome` already went out.
    @Test func guestRevokedBeforeRegistrationIsClosedOnceRegistered() async throws {
        let store = RevokingStore()
        let fixture = try await GuestMeshFixture.make(store: store)
        let guest = DeviceIdentity()
        try await fixture.pinStrongestGuest(guest)
        // `pinStrongestGuest` wrote the pin; the next write is the hello path's metadata refresh.
        await store.armRevocation(of: guest.hostID)

        let connection = await fixture.connect(guest)
        _ = try #require(connection.welcome)
        // The close comes from the handler's own re-check after `register`: wait for its line, then
        // for the connection to be gone.
        let short = GuestMeshFixture.short(guest.hostID)
        let lines = await poll {
            GuestMeshFixture.logLines("mesh: guest \(short) connection closed: revoked")
        }
        #expect(lines.count == 1)
        #expect(await waitForClose(fixture, guest.hostID))
        await fixture.host.stop()
    }
}
