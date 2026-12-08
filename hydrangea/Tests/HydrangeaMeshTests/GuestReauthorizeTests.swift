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

}
