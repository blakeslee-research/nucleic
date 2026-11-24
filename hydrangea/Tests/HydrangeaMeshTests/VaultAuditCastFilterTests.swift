import Foundation
import Testing
import HydrangeaContinuity
import HydrangeaProtocol
import HydrangeaTestSupport

@testable import HydrangeaMesh

/// Credential vault V2, part W1 (vault plan §6.1.1 items 7, 8 and 8a; §6.1.4): `vault.audit` reaches only a member at
/// control scope that advertised `canHoldVaultEntries` on its connection, at both cast fan-out sites (the catch-up tip
/// loop of `serveCastSubscribe` and the `.casts` arm of `deliver`). The scope test and T3's guest rule stay beside it.
/// Through the production path: a real `SyncHost` and `ConnectionHandler` (`GuestMeshFixture`) and a real `SyncClient`.
@Suite struct VaultAuditCastFilterTests {
    private static let origin = String(repeating: "cd", count: 32)
    /// The channels each case is offered: the vault channel, a member channel guests are refused by T3 (`activity`), and
    /// the one channel T3 admits for a guest holding `mesh.view` (`runner.presence`).
    private static let channels = [MeshCastChannel.vaultAudit, MeshCastChannel.activity, MeshCastChannel.runnerPresence]

    /// A `vault.audit` cast. The payload stays opaque at the transport (W3's `VaultAuditEvent` is not read here): the
    /// filter is by channel and recipient only, so a payload that would name a guest as a fill's requester changes
    /// nothing in V2.
    private static func cast(_ channel: String, seq: UInt64) -> WireCast {
        WireCast(
            originHostID: origin, channel: channel, castSeq: seq, mode: .stream,
            typeID: channel == MeshCastChannel.vaultAudit ? "hydrangea.vault.audit.v1" : "t.v1",
            payload: Data([UInt8(truncatingIfNeeded: seq)]),
            sentAt: Date(timeIntervalSince1970: 1_700_000_000))
    }

    enum Recipient: String, CaseIterable, Sendable, CustomStringConvertible {
        case memberWithBit, memberWithoutBit, memberBelowControlWithBit, guestWithCredentialsReceive
        case guestWithoutGrantWithBit, viewGuestWithBit
        var description: String { rawValue }
    }

    private struct Expected {
        /// Channels whose catch-up was asked of the bridge (the tip loop's decision) and so were served.
        let caughtUp: Set<String>
        /// Channels delivered live.
        let live: Set<String>
    }

    private static func expected(_ recipient: Recipient) -> Expected {
        let all = Set(channels)
        switch recipient {
        case .memberWithBit:
            return Expected(caughtUp: all, live: all)
        case .memberWithoutBit, .memberBelowControlWithBit:
            let members: Set = [MeshCastChannel.activity, MeshCastChannel.runnerPresence]
            return Expected(caughtUp: members, live: members)
        case .guestWithCredentialsReceive, .guestWithoutGrantWithBit:
            return Expected(caughtUp: [], live: [])
        case .viewGuestWithBit:
            let admitted: Set = [MeshCastChannel.runnerPresence]
            return Expected(caughtUp: admitted, live: admitted)
        }
    }

    private static func caps(holdsVaultEntries: Bool) -> WireClientCapabilities {
        WireClientCapabilities(
            mesh: 1, canHost: true, canRunAgents: true, canSyncRoster: true, canCast: true,
            canHoldGuests: true, canEnforceGuests: true, canHoldVaultEntries: holdsVaultEntries)
    }

    private static func pinAndConnect(
        _ recipient: Recipient, fixture: GuestMeshFixture
    ) async throws -> GuestMeshFixture.Connection {
        let device = DeviceIdentity()
        var holds = true
        switch recipient {
        case .memberWithBit:
            await fixture.pinMember(device)
        case .memberWithoutBit:
            await fixture.pinMember(device)
            holds = false
        case .memberBelowControlWithBit:
            await fixture.store.upsert(GuestMeshFixture.pin(
                device, kind: .mac, trust: nil, grant: nil, scope: .approve))
        case .guestWithCredentialsReceive:
            // `credentials.receive` for every vault kind, pinned at its floor (`approve`).
            let grant = try GuestGrant.issue(
                to: device.hostID,
                terms: GuestGrantTerms(
                    grants: [.credentialsReceive], kinds: [CredentialKind.vaultEntryPrefix + "*"]),
                revision: 1, grantedAtMilliseconds: 1_001, by: fixture.hostIdentity)
            #expect(grant.scopeFloor == .approve)
            await fixture.store.upsert(GuestMeshFixture.pin(
                device, kind: .mac, trust: .guest, grant: grant, scope: grant.scopeFloor))
        case .guestWithoutGrantWithBit:
            // A guest holding a grant without `credentials.receive` (`mesh.runner`: no cast channel either).
            try await fixture.pinGuest(device, grants: [.meshRunner], projects: [GuestGrant.allProjects])
        case .viewGuestWithBit:
            try await fixture.pinGuest(device, grants: [.meshView], projects: [GuestMeshFixture.grantedKey])
        }
        return await fixture.connect(device, caps: caps(holdsVaultEntries: holds))
    }

    @Test(arguments: Recipient.allCases)
    func vaultAuditReachesOnlyAControlMemberWithTheBit(_ recipient: Recipient) async throws {
        let fixture = try await GuestMeshFixture.make()
        var batches: [String: [CastCatchUp]] = [:]
        for channel in Self.channels {
            batches["\(Self.origin)/\(channel)"] = [CastCatchUp(
                originHostID: Self.origin, channel: channel, mode: .stream, batchIndex: 0,
                casts: [Self.cast(channel, seq: 1)], complete: true, tipSeq: 1)]
        }
        await fixture.bridge.setCastCatchUp(
            tips: Self.channels.map {
                CastTip(originHostID: Self.origin, channel: $0, mode: .stream, tipSeq: 1, floorSeq: 1)
            },
            batches: batches)
        let connection = try await Self.pinAndConnect(recipient, fixture: fixture)
        _ = try #require(connection.welcome)
        let expected = Self.expected(recipient)

        // Catch-up site: the subscribe is served inline, so a message barrier after it follows every batch it sent.
        await connection.client.send(.castSubscribe(CastSubscribe()))
        await GuestMeshFixture.barrier(connection)
        let asked = Set(await fixture.bridge.castCatchUpRequests.map { $0.channel })
        #expect(asked == expected.caughtUp)
        for channel in Self.channels {
            let caughtUp = await connection.recorder.hasBuffered {
                if case .castCatchUp(let batch) = $0 { return batch.channel == channel }
                return false
            }
            #expect(caughtUp == expected.caughtUp.contains(channel), "catch-up \(channel) to \(recipient)")
        }

        // Live site: one broadcast carrying every channel, then the in-order broadcast barrier.
        await fixture.bridge.push(.casts(Self.channels.map { Self.cast($0, seq: 2) }))
        await fixture.broadcastBarrier(connection)
        for channel in Self.channels {
            let live = await connection.recorder.hasBuffered {
                if case .casts(let batch) = $0 { return batch.casts.contains { $0.channel == channel } }
                return false
            }
            #expect(live == expected.live.contains(channel), "live \(channel) to \(recipient)")
        }
        // A live batch made only of `vault.audit` is not sent at all to a recipient it is refused to (no empty batch).
        await fixture.bridge.push(.casts([Self.cast(MeshCastChannel.vaultAudit, seq: 3)]))
        await fixture.broadcastBarrier(connection)
        let vaultOnly = await connection.recorder.hasBuffered {
            if case .casts(let batch) = $0 { return batch.casts.contains { $0.castSeq == 3 } }
            return false
        }
        #expect(vaultOnly == expected.live.contains(MeshCastChannel.vaultAudit))
        #expect(!(await connection.recorder.hasBuffered {
            if case .casts(let batch) = $0 { return batch.casts.isEmpty }
            return false
        }))

        await connection.client.disconnect()
        await fixture.host.stop()
    }

    /// The bit is per connection: a member that reconnects without it stops receiving `vault.audit` on the new connection.
    @Test func theBitIsReadFromEachConnection() async throws {
        let fixture = try await GuestMeshFixture.make()
        let member = DeviceIdentity()
        await fixture.pinMember(member)

        let with = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: true))
        _ = try #require(with.welcome)
        await with.client.send(.castSubscribe(CastSubscribe()))
        await GuestMeshFixture.barrier(with)
        #expect(await fixture.host.clientAdvertisesVaultEntries(member.hostID))
        await fixture.bridge.push(.casts([Self.cast(MeshCastChannel.vaultAudit, seq: 1)]))
        await fixture.broadcastBarrier(with)
        #expect(await with.recorder.hasBuffered {
            if case .casts(let batch) = $0 { return batch.casts.contains { $0.channel == MeshCastChannel.vaultAudit } }
            return false
        })
        await with.client.disconnect()
        _ = await poll { await fixture.host.hasConnection(deviceID: member.hostID) ? [] : [true] }

        let without = await fixture.connect(member, caps: Self.caps(holdsVaultEntries: false))
        _ = try #require(without.welcome)
        await without.client.send(.castSubscribe(CastSubscribe()))
        await GuestMeshFixture.barrier(without)
        #expect(!(await fixture.host.clientAdvertisesVaultEntries(member.hostID)))
        await fixture.bridge.push(.casts([Self.cast(MeshCastChannel.vaultAudit, seq: 2)]))
        await fixture.broadcastBarrier(without)
        #expect(!(await without.recorder.hasBuffered {
            if case .casts(let batch) = $0 { return batch.casts.contains { $0.channel == MeshCastChannel.vaultAudit } }
            return false
        }))
        await without.client.disconnect()
        await fixture.host.stop()
    }
}
