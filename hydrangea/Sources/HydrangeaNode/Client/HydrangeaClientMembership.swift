import Foundation
import HydrangeaProtocol
import HydrangeaMesh

extension HydrangeaNode {
    /// `requestedGrants` asks the accepting Mac for guest rights (tenancy plan §4); with
    /// `requireGuestHolder` a host whose `Welcome` lacks `canHoldGuests` is refused with
    /// `PeerPairError.hostCannotHoldGuests` before this node stores anything.
    func joinNodeMesh(
        with code: String,
        requestedGrants: [DeviceGrant]? = nil,
        requireGuestHolder: Bool = false
    ) async throws -> MeshPeer {
        guard let committed = currentCommittedClient() else {
            throw HydrangeaRemoteRequestError.meshOffline
        }
        await republishLocalAddresses(generationID: committed.generationID)
        guard currentCommittedClient(expectedGenerationID: committed.generationID) != nil else {
            throw HydrangeaRemoteRequestError.meshOffline
        }

        let operationID = UUID()
        let pairingTask = Task<MeshPeer, Error> {
            let presence: PeerClient.PeerPresence
            if requestedGrants == nil, !requireGuestHolder {
                presence = try await committed.runtime.pair(with: code)
            } else {
                presence = try await committed.runtime.pair(
                    with: code,
                    requestedGrants: requestedGrants,
                    requireGuestHolder: requireGuestHolder)
            }
            return MeshPeer(presence)
        }
        outboundPairingTasks[operationID] = pairingTask
        let result: Result<MeshPeer, Error>
        do { result = .success(try await pairingTask.value) }
        catch { result = .failure(error) }
        outboundPairingTasks[operationID] = nil

        switch result {
        case .failure(let error):
            if error is CancellationError || error as? PeerPairError == .meshOffline {
                throw HydrangeaRemoteRequestError.meshOffline
            }
            throw error
        case .success(let peer):
            // Persistence may have won just before teardown cancelled the operation. In that
            // deterministic race the old-generation call succeeds; the next generation reloads
            // the durable pin after the teardown barrier below.
            guard currentCommittedClient(
                expectedGenerationID: committed.generationID) != nil
            else { return peer }
            await committed.runtime.reconcile()
            await refreshPairedDevices(expectedGenerationID: committed.generationID)
            guard currentCommittedClient(
                expectedGenerationID: committed.generationID) != nil
            else { return peer }
            await gossipRosterIfChanged(generationID: committed.generationID)
            let presences = await committed.runtime.presences()
            guard currentCommittedClient(
                expectedGenerationID: committed.generationID) != nil
            else { return peer }
            publishPeerSnapshot(
                presences.map(MeshPeer.init),
                generationID: committed.generationID)
            return peer
        }
    }

    func revokeNodePairedDevice(id: String) async -> Bool {
        // The app forgets the device's casts after a revoke, whatever this returns: its presence
        // goes here too, so a fresh reset from it later is not refused by an old record.
        forgetRunnerPresenceOrigin(id)
        guard let server = currentCommittedServer(),
              await server.store.device(id) != nil,
              currentCommittedServer(expectedGenerationID: server.generationID) != nil
        else {
            // Again: a batch from the device already on its way may have landed during the awaits.
            forgetRunnerPresenceOrigin(id)
            return false
        }
        // The durable local tombstone must not wait on the best-effort Relay request.
        await server.host.tombstone(deviceID: id)
        await refreshPairedDevices(expectedGenerationID: server.generationID)
        if let client = currentCommittedClient(expectedGenerationID: server.generationID) {
            await client.runtime.reconcile()
            if currentCommittedClient(expectedGenerationID: server.generationID) != nil {
                await gossipRosterIfChanged(generationID: server.generationID)
            }
        }
        do { try await server.transports.revokeRelayMembership(deviceID: id) }
        catch {
            diagnosticsLog.append(
                subsystem: .server,
                message: "relay membership revoke failed for \(id): "
                    + error.localizedDescription,
                at: serverDependencies.clock.now())
        }
        // Again, now the link is closed: a batch from the device (or a mirror's forward of its
        // casts) already queued when the first forget ran put its card, record or cursor back.
        forgetRunnerPresenceOrigin(id)
        return true
    }

    /// Replaces a pinned guest's grant with `terms` at the next revision, signed by this node, and
    /// gossips the roster (tenancy plan §4, item 4). Only a member Mac signs: the node refuses when
    /// its own kind is not `mac`, and when the device is not a pinned guest. A grantless guest
    /// (pinned awaiting confirmation) gets revision 1.
    func updateNodeGuestGrant(
        deviceID: String,
        terms: GuestGrantTerms
    ) async throws -> GuestGrant {
        guard let server = currentCommittedServer() else {
            throw HydrangeaGuestGrantError.serverUnavailable
        }
        guard server.configuration.selfKind == .mac else {
            diagnosticsLog.append(
                subsystem: .server,
                message: "pairing: grant edit for \(deviceID.prefix(8)) refused: "
                    + "this node is not a member mac",
                at: serverDependencies.clock.now())
            throw HydrangeaGuestGrantError.notAMemberMac
        }
        guard let device = await server.store.device(deviceID), device.isGuest else {
            throw HydrangeaGuestGrantError.notAPairedGuest
        }
        guard currentCommittedServer(expectedGenerationID: server.generationID) != nil else {
            throw HydrangeaGuestGrantError.serverUnavailable
        }
        let revision = (device.grant?.revision ?? 0) &+ 1
        let grant: GuestGrant
        do {
            grant = try GuestGrant.issue(
                to: deviceID,
                terms: terms,
                revision: revision,
                grantedAtMilliseconds: Self.milliseconds(serverDependencies.clock.now()),
                by: server.identity)
        } catch {
            throw HydrangeaGuestGrantError.signingFailed(String(describing: error))
        }
        var updated = device
        updated.trust = .guest
        updated.grant = grant
        // The floor follows the grant in both directions, so narrowing a grant narrows the pin.
        updated.scope = grant.scopeFloor
        await server.store.upsert(updated)
        diagnosticsLog.append(
            subsystem: .server,
            message: "pairing: grant for \(deviceID.prefix(8)) revised to r\(revision) "
                + "(\(grant.grants.map(\.rawValue).joined(separator: ",")))",
            at: serverDependencies.clock.now())
        await refreshPairedDevices(expectedGenerationID: server.generationID)
        if let client = currentCommittedClient(expectedGenerationID: server.generationID) {
            await client.runtime.reconcile()
            if currentCommittedClient(expectedGenerationID: server.generationID) != nil {
                await gossipRosterIfChanged(generationID: server.generationID)
            }
        }
        return grant
    }

    static func milliseconds(_ date: Date) -> UInt64 {
        let value = date.timeIntervalSince1970 * 1000
        return value.isFinite && value > 0 ? UInt64(value) : 0
    }

    /// Routes a grant a host returned in `Welcome` (this node paired as a guest) to the local
    /// store. `PeerClient` has already checked that it names this node, was issued by that host
    /// and verifies against the host's pinned signing key; the same path serves a grant on a
    /// reconnect Welcome, so a host's revised grant lands here too.
    func installReceivedGrantHandler(
        _ runtime: any HydrangeaPeerClientRuntime,
        generationID: UInt64
    ) async {
        await runtime.setReceivedGrantHandler { [weak self] grant, hostID in
            await self?.recordReceivedGrant(grant, from: hostID, generationID: generationID)
        }
    }

    func recordReceivedGrant(
        _ grant: GuestGrant,
        from hostID: String,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        if await receivedGrantStore.record(grant, from: hostID) {
            diagnosticsLog.append(
                subsystem: .client,
                message: "pairing: received guest grant r\(grant.revision) from "
                    + "\(hostID.prefix(8)) (\(grant.grants.map(\.rawValue).joined(separator: ",")))",
                at: serverDependencies.clock.now())
        }
    }

    func leaveNodeMesh() async -> [String] {
        guard let server = currentCommittedServer() else { return [] }
        // T3-11 (owner decision y): the departing set is every session-owning pin and every guest
        // pin, whatever kind the guest declares, since its grant was given by the mesh this node
        // is leaving. Phones and member `headless` pins stay.
        let devices = await server.store.all()
            .filter { $0.kind.canOwnSessions || $0.isGuest }
            .sorted { $0.deviceID < $1.deviceID }
        var tombstonedDeviceIDs: [String] = []
        var tombstonedGuests = 0
        // Complete the whole local batch before the first best-effort Relay request.
        for device in devices {
            guard currentCommittedServer(expectedGenerationID: server.generationID) != nil else {
                break
            }
            await server.host.tombstone(deviceID: device.deviceID)
            tombstonedDeviceIDs.append(device.deviceID)
            if device.isGuest { tombstonedGuests += 1 }
        }
        diagnosticsLog.append(
            subsystem: .server,
            message: "mesh: leaving the mesh tombstoned \(tombstonedGuests) guest(s)",
            at: serverDependencies.clock.now())
        // The refresh sees the guests' pins gone, so `reauthorizeGuests()` closes their live
        // connections; the relay loop below revokes their memberships with the members'.
        await refreshPairedDevices(expectedGenerationID: server.generationID)
        if let client = currentCommittedClient(expectedGenerationID: server.generationID) {
            await client.runtime.reconcile()
            if currentCommittedClient(expectedGenerationID: server.generationID) != nil {
                await gossipRosterIfChanged(generationID: server.generationID)
            }
        }
        for deviceID in tombstonedDeviceIDs {
            do { try await server.transports.revokeRelayMembership(deviceID: deviceID) }
            catch {
                diagnosticsLog.append(
                    subsystem: .server,
                    message: "relay membership revoke failed for \(deviceID): "
                        + error.localizedDescription,
                    at: serverDependencies.clock.now())
            }
        }
        return tombstonedDeviceIDs
    }

    /// Teardown barrier: no next-generation store actor is constructed until every old pairing
    /// task has observed cancellation or completed its already-won durable pin.
    func cancelAndDrainOutboundPairingTasks(generationID: UInt64) async {
        _ = generationID
        let tasks = Array(outboundPairingTasks.values)
        outboundPairingTasks.removeAll()
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.result }
    }

    func mergeClientMeshRoster(
        _ push: MeshRosterPush,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID),
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        // The sender is threaded through so a roster from a guest introduces nothing
        // (tenancy plan §3.5, rule 1).
        let changed = await MeshRosterMerge.apply(
            push,
            into: server.store,
            selfDeviceID: server.identity.hostID,
            sender: deviceID)
        guard changed,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        await refreshPairedDevices(expectedGenerationID: generationID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await client.runtime.reconcile()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await gossipRosterIfChanged(generationID: generationID)
    }

    func nodeMeshPeersChanged(generationID: UInt64) async {
        guard let client = currentCommittedClient(expectedGenerationID: generationID) else {
            return
        }
        await refreshPairedDevices(expectedGenerationID: generationID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await client.runtime.reconcile()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await gossipRosterIfChanged(generationID: generationID)
    }

    func nodeMeshRoster(generationID: UInt64) async -> MeshRosterPush {
        guard let server = currentCommittedServer(expectedGenerationID: generationID) else {
            return MeshRosterPush()
        }
        return MeshRosterPush(
            members: await server.store.all().map(MeshMember.init(pinned:)),
            tombstones: await server.store.tombstones())
    }

    private func gossipRosterIfChanged(generationID: UInt64) async {
        guard let server = currentCommittedServer(expectedGenerationID: generationID),
              let client = currentCommittedClient(expectedGenerationID: generationID)
        else { return }
        let roster = await nodeMeshRoster(generationID: generationID)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        let signature = roster.deduplicatedHydrangeaSignature
        guard signature != lastGossipedRoster else { return }
        lastGossipedRoster = signature
        await server.host.broadcastMeshRoster(roster)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await client.runtime.pushRoster(roster)
    }
}

private extension MeshRosterPush {
    var deduplicatedHydrangeaSignature: MeshRosterPush {
        MeshRosterPush(
            members: members.map { member in
                MeshMember(
                    deviceID: member.deviceID,
                    label: member.label,
                    kind: member.kind,
                    capabilities: member.capabilities,
                    staticPublicKey: member.staticPublicKey,
                    addresses: member.addresses.map {
                        PeerAddresses(
                            lanHint: $0.lanHint,
                            tailnet: $0.tailnet,
                            relayRoomID: $0.relayRoomID,
                            updatedAt: nil)
                    },
                    pairedAt: member.pairedAt,
                    lastSeenAt: nil,
                    // A revised grant (higher revision, new signature) must count as a change or
                    // it never re-gossips; trust likewise.
                    trust: member.trust,
                    grant: member.grant)
            },
            tombstones: tombstones)
    }
}
