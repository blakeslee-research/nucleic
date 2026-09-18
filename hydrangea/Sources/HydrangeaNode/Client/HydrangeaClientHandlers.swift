import Foundation
import HydrangeaProtocol
import HydrangeaMesh

extension HydrangeaNode {
    func mergeRunnerPoolCredential(
        _ credential: WireRunnerPoolCredential,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await delegates.credentials?.mergeRunnerPoolCredential(credential)
    }

    func clientCredentialManifest(generationID: UInt64) async -> CredentialManifest? {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        guard let manifest = await delegate.credentialManifest(tombstones: tombstones),
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return nil }
        return CredentialManifest(
            records: manifest.records.filter { record in
                !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
            },
            leases: manifest.leases,
            sealingPublicKey: manifest.sealingPublicKey,
            tombstones: tombstones,
            landedProjectKeyRevisions: manifest.landedProjectKeyRevisions)
    }

    /// Answers a `credentialNeeded` whose requester is not known — a transport that cannot tell us
    /// which authenticated peer asked. The delegate's identity-free seal refuses every kind whose
    /// audience depends on the recipient, so this path can offer no project keys.
    func clientSealCredentials(
        _ need: WireCredentialNeed,
        generationID: UInt64
    ) async -> SealedCredentialEnvelope? {
        await sealCredentials(need, requester: nil, generationID: generationID)
    }

    /// Answers a `credentialNeeded` that arrived on an authenticated connection: `deviceID` is the
    /// pin-verified peer and `kind` its locally pinned kind, both supplied by the transport rather
    /// than read out of the need. This is the only path that can seal Hydrangea project keys, and
    /// the delegate still decides whether this particular requester may have them (slice-4 §3.3).
    func clientSealCredentials(
        _ need: WireCredentialNeed,
        requestedBy deviceID: String,
        kind: PeerKind,
        generationID: UInt64
    ) async -> SealedCredentialEnvelope? {
        await sealCredentials(
            need, requester: (deviceID: deviceID, kind: kind), generationID: generationID)
    }

    private func sealCredentials(
        _ need: WireCredentialNeed,
        requester: (deviceID: String, kind: PeerKind)?,
        generationID: UInt64
    ) async -> SealedCredentialEnvelope? {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        let sealed: SealedCredentialEnvelope?
        if let requester {
            sealed = await delegate.sealCredentials(
                for: need,
                requestedBy: requester.deviceID,
                kind: requester.kind,
                tombstones: tombstones)
        } else {
            sealed = await delegate.sealCredentials(
                for: need,
                tombstones: tombstones)
        }
        guard let envelope = sealed,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return nil }
        let records = envelope.records.filter { record in
            !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
        }
        return records.isEmpty ? nil : SealedCredentialEnvelope(records: records)
    }

    /// Lands a `credentialUpdate` whose sender is not known — a transport that cannot tell us which
    /// authenticated peer pushed it. The delegate's identity-free landing has no project-key arm, so
    /// this path merges no key bundles.
    func clientLandCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        generationID: UInt64
    ) async {
        await landCredentialUpdate(envelope, producer: nil, generationID: generationID)
    }

    /// Lands a `credentialUpdate` that arrived on an authenticated connection: `deviceID` is the
    /// pin-verified sender and `kind` its locally pinned kind, both supplied by the transport rather
    /// than read out of the envelope. This is the only path that can land Hydrangea project keys —
    /// a runner's aggregate is keyed by the authenticated producer — and the delegate still decides
    /// whether this particular sender may produce them (slice-4 §3.2, §6.3).
    func clientLandCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        kind: PeerKind,
        generationID: UInt64
    ) async {
        await landCredentialUpdate(
            envelope, producer: (deviceID: deviceID, kind: kind), generationID: generationID)
    }

    private func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        producer: (deviceID: String, kind: PeerKind)?,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return }
        guard let tombstones = await credentialTombstones() else { return }
        let filtered = SealedCredentialEnvelope(records: envelope.records.filter { record in
            !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
        })
        guard !filtered.records.isEmpty else { return }
        if let producer {
            _ = await delegate.landCredentialUpdate(
                filtered,
                from: producer.deviceID,
                kind: producer.kind,
                tombstones: tombstones)
        } else {
            _ = await delegate.landCredentialUpdate(filtered, tombstones: tombstones)
        }
    }

    func clientLandCredentialRevocation(
        _ tombstones: [CredentialTombstone],
        from deviceID: String,
        generationID: UInt64
    ) async {
        await landCredentialRevocation(
            tombstones,
            excluding: deviceID,
            generationID: generationID)
    }

    func hostCredentialNeed(generationID: UInt64) async -> WireCredentialNeed? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        let need = await delegate.credentialNeed(tombstones: tombstones)
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return nil
        }
        return need
    }

    func hostRunnerPoolCredential(generationID: UInt64) async -> WireRunnerPoolCredential? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return nil
        }
        return await delegates.credentials?.runnerPoolCredential()
    }

    func hostCredentialTombstones(generationID: UInt64) async -> [CredentialTombstone]? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return nil
        }
        return await credentialTombstones()
    }

    func hostBeginAgentLogin(
        _ request: WireAgentLoginBegin,
        from deviceID: String,
        generationID: UInt64
    ) async -> AsyncStream<HydrangeaAgentLoginEvent>? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil,
              let credentials = delegates.credentials
        else { return nil }
        return await credentials.beginAgentLogin(request, from: deviceID)
    }

    func hostDeliverAgentLoginCallback(
        _ callback: WireAgentLoginCallback,
        generationID: UInt64
    ) async {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        await delegates.credentials?.deliverAgentLoginCallback(callback)
    }

    func hostCancelAgentLogin(requestID: String, generationID: UInt64) async {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        await delegates.credentials?.cancelAgentLogin(requestID: requestID)
    }

    func hostProviderAuthStatuses(generationID: UInt64) async -> [WireProviderAuthStatus] {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return []
        }
        return await delegates.credentials?.providerAuthStatuses() ?? []
    }

    func hostLandCredentialProvision(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return }
        guard let tombstones = await credentialTombstones() else { return }
        let filtered = SealedCredentialEnvelope(records: envelope.records.filter { record in
            !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
        })
        guard !filtered.records.isEmpty else { return }
        _ = await delegate.landCredentialProvision(
            filtered,
            from: deviceID,
            tombstones: tombstones)
    }

    func landCredentialRevocation(
        _ incoming: [CredentialTombstone],
        excluding deviceID: String?,
        generationID: UInt64
    ) async {
        guard !incoming.isEmpty,
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        let kinds = Array(Set(incoming.map(\.kind))).sorted { $0.rawValue < $1.rawValue }
        let stamps = await delegates.credentials?.credentialRevisionStamps(for: kinds) ?? []
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        let freshness = Dictionary(
            stamps.map { ($0.kind, $0.updatedAt) },
            uniquingKeysWith: max)
        let absorbed = incoming.map { stone in
            freshness[stone.kind].map(stone.absorbing(freshness:)) ?? stone
        }
        let fresh: [CredentialTombstone]
        do {
            fresh = try await persistenceCoordinator.recordCredentialTombstones(absorbed)
        } catch {
            // The coordinator reports the failed gate and completes live-failure teardown.
            return
        }
        guard !fresh.isEmpty else { return }
        await delegates.credentials?.deleteCredentialMaterial(
            HydrangeaCredentialDeletionBatch(tombstones: fresh))
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        await server.host.broadcastCredentialRevocation(fresh, excluding: deviceID)
        if let client = currentCommittedClient(expectedGenerationID: generationID) {
            await client.runtime.pushCredentialRevocation(fresh)
        }
    }

    func credentialTombstones() async -> [CredentialTombstone]? {
        guard let tombstones = try? await persistenceCoordinator.credentialTombstones()
        else { return nil }
        return tombstones.sorted {
                if $0.kind.rawValue != $1.kind.rawValue {
                    return $0.kind.rawValue < $1.kind.rawValue
                }
                if $0.originDeviceID != $1.originDeviceID {
                    return $0.originDeviceID < $1.originDeviceID
                }
                return $0.deletedAt < $1.deletedAt
            }
    }

    func executeIntelligence(
        _ request: WireIntelligenceRequest,
        generationID: UInt64
    ) async -> WireIntelligenceResult {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil,
              let executor = delegates.intelligence
        else {
            return WireIntelligenceResult(
                id: request.id,
                error: "no local model available")
        }
        let result = await executor.execute(request)
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
            return WireIntelligenceResult(
                id: request.id,
                error: "Hydrangea client generation is no longer active")
        }
        guard result.id == request.id else {
            return WireIntelligenceResult(
                id: request.id,
                error: "intelligence executor returned a mismatched request ID")
        }
        return result
    }

    func clientCastCursors(generationID: UInt64) async -> [CastCursor] {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return [] }
        return await serverDependencies.clientDependencies.castMigrationPort.subscriptionCursors()
    }

    func clientIngestCast(
        _ event: PeerClient.PeerCastEvent,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        let presenceChanged = ingestRunnerPresence(event)
        await serverDependencies.clientDependencies.castMigrationPort.ingest(
            event,
            from: deviceID)
        if presenceChanged {
            requestDispatchDrain()
            scheduleRebalanceSweep()
        }
    }

    func clientApplyRevert(
        sessionID: SessionID,
        throughSeq: UInt64,
        revertEpoch: UInt64?,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        await serverDependencies.clientDependencies.revertMigrationPort.apply(
            sessionID: sessionID,
            throughSeq: throughSeq,
            revertEpoch: revertEpoch,
            from: deviceID)
    }
}

private extension Array where Element == CredentialTombstone {
    func suppresses(kind: CredentialKind, updatedAt: Date) -> Bool {
        first { $0.kind == kind }?.suppresses(recordUpdatedAt: updatedAt) ?? false
    }
}
