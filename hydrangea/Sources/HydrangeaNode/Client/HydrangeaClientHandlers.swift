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
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return nil }
        // Credential vault plan §6.1 (W4, path 1): the vault's descriptors ride beside the app's,
        // and nothing vault comes back from the delegate.
        let vaultActive = await vaultIsActive()
        let delegate = delegates.credentials
        guard delegate != nil || vaultActive else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        var base: CredentialManifest?
        if let delegate {
            base = await delegate.credentialManifest(tombstones: tombstones.withoutVaultKinds)
            guard currentCommittedClient(expectedGenerationID: generationID) != nil else {
                return nil
            }
        }
        guard base != nil || vaultActive else { return nil }
        let vault = await vaultManifestPart()
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return nil }
        let appRecords = (base?.records ?? []).filter { !$0.kind.isVaultEntry }
        return CredentialManifest(
            records: (appRecords + (vault?.descriptors ?? [])).filter { record in
                !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
            },
            leases: (base?.leases ?? []).filter { !$0.kind.isVaultEntry },
            sealingPublicKey: base?.sealingPublicKey ?? vault?.sealingPublicKey,
            tombstones: tombstones,
            landedProjectKeyRevisions: base?.landedProjectKeyRevisions)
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

    /// Credential vault plan §6.1 (W4, paths 2 and 3): the vault kinds of an authenticated need go
    /// to the replicator, which also learns the requester's sealing key from it; the identity-free
    /// path seals no vault kind (row S1). The delegate is called only with the other kinds, and not
    /// at all when none remain.
    private func sealCredentials(
        _ need: WireCredentialNeed,
        requester: (deviceID: String, kind: PeerKind)?,
        generationID: UInt64
    ) async -> SealedCredentialEnvelope? {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return nil }
        let vaultActive = await vaultIsActive()
        let delegate = delegates.credentials
        guard delegate != nil || vaultActive else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        let vaultKinds = need.kinds.filter(\.isVaultEntry)
        let otherKinds = need.kinds.filter { !$0.isVaultEntry }
        var records: [SealedCredentialRecord] = []
        if let requester, vaultActive {
            records += await vaultAnswerNeed(
                vaultKinds, sealingKey: need.sealingPublicKey, from: requester.deviceID)
        } else if !vaultKinds.isEmpty {
            logVaultDropped(
                "need of \(vaultKinds.count) kind(s)", from: requester?.deviceID,
                reason: requester == nil ? "unauthenticated" : "vaultOff")
        }
        if let delegate, !otherKinds.isEmpty {
            let rest = WireCredentialNeed(kinds: otherKinds, sealingPublicKey: need.sealingPublicKey)
            let sealed: SealedCredentialEnvelope?
            if let requester {
                sealed = await delegate.sealCredentials(
                    for: rest,
                    requestedBy: requester.deviceID,
                    kind: requester.kind,
                    tombstones: tombstones.withoutVaultKinds)
            } else {
                sealed = await delegate.sealCredentials(
                    for: rest,
                    tombstones: tombstones.withoutVaultKinds)
            }
            records += (sealed?.records ?? []).filter { !$0.kind.isVaultEntry }
        }
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return nil }
        records = records.filter { record in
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

    /// Credential vault plan §6.1 (W4, paths 4 and 5): vault records go to the replicator with the
    /// authenticated sender (the identity-free path is refused there, row S1); the delegate sees
    /// only the other kinds.
    private func landCredentialUpdate(
        _ envelope: SealedCredentialEnvelope,
        producer: (deviceID: String, kind: PeerKind)?,
        generationID: UInt64
    ) async {
        guard currentCommittedClient(expectedGenerationID: generationID) != nil else { return }
        guard let tombstones = await credentialTombstones() else { return }
        let vaultRecords = envelope.records.filter { $0.kind.isVaultEntry }
        if !vaultRecords.isEmpty,
           await !vaultReceive(
               vaultRecords, from: producer?.deviceID, fromHost: true, tombstones: tombstones)
        {
            logVaultDropped(
                "\(vaultRecords.count) record(s)", from: producer?.deviceID, reason: "vaultOff")
        }
        guard let delegate = delegates.credentials,
              currentCommittedClient(expectedGenerationID: generationID) != nil
        else { return }
        let filtered = SealedCredentialEnvelope(records: envelope.records.filter { record in
            !record.kind.isVaultEntry
                && !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
        })
        guard !filtered.records.isEmpty else { return }
        if let producer {
            _ = await delegate.landCredentialUpdate(
                filtered,
                from: producer.deviceID,
                kind: producer.kind,
                tombstones: tombstones.withoutVaultKinds)
        } else {
            _ = await delegate.landCredentialUpdate(
                filtered, tombstones: tombstones.withoutVaultKinds)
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
            generationID: generationID,
            vaultFromHost: true)
    }

    /// Credential vault plan §6.1 (W4): this host's need goes to every connecting client, so it
    /// carries no vault kind; the replicator asks each vault-holding client on its own
    /// (`SyncHost.pushCredentialNeed`).
    func hostCredentialNeed(generationID: UInt64) async -> WireCredentialNeed? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil,
              let delegate = delegates.credentials
        else { return nil }
        guard let tombstones = await credentialTombstones() else { return nil }
        let need = await delegate.credentialNeed(tombstones: tombstones.withoutVaultKinds)
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return nil
        }
        guard let need else { return nil }
        let kinds = need.kinds.filter { !$0.isVaultEntry }
        guard kinds.count != need.kinds.count else { return need }
        return WireCredentialNeed(kinds: kinds, sealingPublicKey: need.sealingPublicKey)
    }

    func hostRunnerPoolCredential(generationID: UInt64) async -> WireRunnerPoolCredential? {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else {
            return nil
        }
        return await delegates.credentials?.runnerPoolCredential()
    }

    /// The post-hello tombstone push (W4, path 12) carries vault tombstones too: part W1's
    /// `deliverCredentialRevocation` filter keeps them from a peer without the bit, and T3 from a
    /// guest.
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

    /// Credential vault plan §6.1 (W4, path 6): vault records go to the replicator with the
    /// authenticated sender; the delegate sees only the other kinds.
    func hostLandCredentialProvision(
        _ envelope: SealedCredentialEnvelope,
        from deviceID: String,
        generationID: UInt64
    ) async {
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        guard let tombstones = await credentialTombstones() else { return }
        let vaultRecords = envelope.records.filter { $0.kind.isVaultEntry }
        if !vaultRecords.isEmpty,
           await !vaultReceive(vaultRecords, from: deviceID, fromHost: false, tombstones: tombstones)
        {
            logVaultDropped("\(vaultRecords.count) record(s)", from: deviceID, reason: "vaultOff")
        }
        guard let delegate = delegates.credentials,
              currentCommittedServer(expectedGenerationID: generationID) != nil
        else { return }
        let filtered = SealedCredentialEnvelope(records: envelope.records.filter { record in
            !record.kind.isVaultEntry
                && !tombstones.suppresses(kind: record.kind, updatedAt: record.updatedAt)
        })
        guard !filtered.records.isEmpty else { return }
        _ = await delegate.landCredentialProvision(
            filtered,
            from: deviceID,
            tombstones: tombstones.withoutVaultKinds)
    }

    /// Credential vault plan §6.1 (W4, path 7, and table T): vault tombstones pass the replicator's
    /// sender rules unless they are this device's own deletion (`vaultLocalDeletion`, row T1);
    /// vault freshness comes from the replicator, not the delegate; the delegate deletes only app
    /// material, and the replicator removes the vault's (row T6). `vaultFromHost` names the side the
    /// sender is on for row T4 (true: our host; false: our client; nil: either).
    func landCredentialRevocation(
        _ incoming: [CredentialTombstone],
        excluding deviceID: String?,
        generationID: UInt64,
        vaultFromHost: Bool? = nil,
        vaultLocalDeletion: Bool = false
    ) async {
        guard !incoming.isEmpty,
              let server = currentCommittedServer(expectedGenerationID: generationID)
        else { return }
        var accepted = incoming.filter { !$0.kind.isVaultEntry }
        let vaultIncoming = incoming.filter { $0.kind.isVaultEntry }
        if !vaultIncoming.isEmpty {
            if let honoured = await vaultAcceptTombstones(
                vaultIncoming, from: deviceID, fromHost: vaultFromHost, local: vaultLocalDeletion)
            {
                accepted += honoured
            } else {
                logVaultDropped(
                    "\(vaultIncoming.count) tombstone(s)", from: deviceID, reason: "vaultOff")
            }
        }
        guard !accepted.isEmpty,
              currentCommittedServer(expectedGenerationID: generationID) != nil
        else { return }
        let kinds = Array(Set(accepted.map(\.kind))).sorted { $0.rawValue < $1.rawValue }
        let appKinds = kinds.filter { !$0.isVaultEntry }
        var stamps: [HydrangeaCredentialRevisionStamp] = []
        if !appKinds.isEmpty {
            stamps = await delegates.credentials?.credentialRevisionStamps(for: appKinds) ?? []
        }
        let vaultStamps = await vaultRevisionStamps(for: kinds.filter(\.isVaultEntry))
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        let freshness = Dictionary(
            stamps.filter { !$0.kind.isVaultEntry }.map { ($0.kind, $0.updatedAt) }
                + vaultStamps.map { ($0.key, $0.value) },
            uniquingKeysWith: max)
        let absorbed = accepted.map { stone in
            freshness[stone.kind].map(stone.absorbing(freshness:)) ?? stone
        }
        let fresh: [CredentialTombstone]
        do {
            fresh = try await persistenceCoordinator.recordCredentialTombstonesKeepingVaultKinds(absorbed)
        } catch {
            // The coordinator reports the failed gate and completes live-failure teardown.
            return
        }
        guard !fresh.isEmpty else { return }
        let appFresh = fresh.filter { !$0.kind.isVaultEntry }
        if !appFresh.isEmpty {
            await delegates.credentials?.deleteCredentialMaterial(
                HydrangeaCredentialDeletionBatch(tombstones: appFresh))
        }
        let vaultFresh = fresh.filter { $0.kind.isVaultEntry }
        if !vaultFresh.isEmpty {
            await vaultApplyDeletions(vaultFresh, from: vaultLocalDeletion ? nil : deviceID)
        }
        guard currentCommittedServer(expectedGenerationID: generationID) != nil else { return }
        await server.host.broadcastCredentialRevocationKeepingVaultKinds(fresh, excluding: deviceID)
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
        let presenceChanged = ingestRunnerPresence(event, from: deviceID)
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
