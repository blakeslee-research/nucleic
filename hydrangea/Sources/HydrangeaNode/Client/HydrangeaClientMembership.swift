import Foundation
import HydrangeaProtocol
import HydrangeaMesh

extension HydrangeaNode {
    func joinNodeMesh(with code: String) async throws -> MeshPeer {
        guard let committed = currentCommittedClient() else {
            throw HydrangeaRemoteRequestError.meshOffline
        }
        await republishLocalAddresses(generationID: committed.generationID)
        guard currentCommittedClient(expectedGenerationID: committed.generationID) != nil else {
            throw HydrangeaRemoteRequestError.meshOffline
        }

        let operationID = UUID()
        let pairingTask = Task<MeshPeer, Error> {
            let presence = try await committed.runtime.pair(with: code)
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
        guard let server = currentCommittedServer(),
              await server.store.device(id) != nil,
              currentCommittedServer(expectedGenerationID: server.generationID) != nil
        else { return false }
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
        return true
    }

    func leaveNodeMesh() async -> [String] {
        guard let server = currentCommittedServer() else { return [] }
        let devices = await server.store.all()
            .filter { $0.kind.canOwnSessions }
            .sorted { $0.deviceID < $1.deviceID }
        var tombstonedDeviceIDs: [String] = []
        // Complete the whole local batch before the first best-effort Relay request.
        for device in devices {
            guard currentCommittedServer(expectedGenerationID: server.generationID) != nil else {
                break
            }
            await server.host.tombstone(deviceID: device.deviceID)
            tombstonedDeviceIDs.append(device.deviceID)
        }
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
        _ = deviceID
        guard let client = currentCommittedClient(expectedGenerationID: generationID),
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        let changed = await MeshRosterMerge.apply(
            push,
            into: server.store,
            selfDeviceID: server.identity.hostID)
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
                    lastSeenAt: nil)
            },
            tombstones: tombstones)
    }
}
