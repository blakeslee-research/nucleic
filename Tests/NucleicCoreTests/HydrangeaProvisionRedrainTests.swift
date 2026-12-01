import HydrangeaMesh
import HydrangeaContinuity
#if os(macOS)
import Foundation
import Testing
import HydrangeaProtocol

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

@testable import HydrangeaCore
@testable import HydrangeaNode
@testable import NucleicCore

/// Slice-4 §8.3: the whole provision → presence → redrain chain, on two real `AppStore`s with no
/// socket between them.
///
/// A is a dispatching Mac with an enrolled project, a parked chat, and a real producer inventory.
/// B is a freshly paired `.cloud` runner with a real `RunnerCredentialVault` and a recover-only
/// durability seam — the `#else` shape of `HydrangeaDurabilityEscrowSeam.makeLive`, spelled
/// explicitly so it is under test on macOS too.
///
/// The mesh is replaced by three deliberate hand-offs: A's freshly sealed bundle is handed to
/// `receiveCredentialProvision` (the real delegate — nothing here reaches into the vault), B's
/// published presence card is handed to A as the dispatch context, and A's drains are driven
/// directly. Everything in between — the merge, the custody purge, the presence publication, the
/// drain request, the ranking — is production code.
///
/// The order assertion is the point of §4.3, so publications and drain requests are recorded into
/// one sequence rather than two counters: purge, then publish, then drain.
/// File scope, not static members: the service and seam closures below are `@Sendable`, and a
/// `static let` on this `@MainActor` suite would be main-actor isolated and unreadable from them.
private let dispatcherDeviceID = "MAC-DISPATCHER"
private let runnerDeviceID = "CLOUD-RUNNER"
private let redrainTick = Date(timeIntervalSince1970: 1_700_000_000)

@MainActor
@Suite(
    "Hydrangea provision, presence, and redrain", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct HydrangeaProvisionRedrainTests {
    @Test("A sealed bundle lands, presence gains the exact pair, and only then does a drain reach the materializer arm")
    func provisionLandsThenPublishesThenRedrains() async throws {
        let recorder = RedrainRecorder()

        // MARK: Runner B — the paired cloud device that holds no key yet.

        let b = try await AppStoreHydrangeaFixture()
        defer { b.cleanup() }
        let runnerHome = try Self.temporaryDirectory("provision-redrain-home")
        defer { try? FileManager.default.removeItem(at: runnerHome) }
        // A throwaway sealing keypair rather than `loadOrCreate`: the vault is the *recipient*
        // here, and minting through the loader would write into this machine's real secret store.
        let vault = RunnerCredentialVault(
            home: runnerHome,
            sealingKeyBytes: Curve25519.KeyAgreement.PrivateKey().rawRepresentation)
        b.store.runnerCredentialVault = vault
        b.store.syncHostName = "Cloud runner"
        b.store.syncHostID = runnerDeviceID
        b.store.meshSelfKind = .cloud
        b.store.hydrangeaOwnerDeviceIDProvider.install(runnerDeviceID)
        b.store.pairedDevices = [PairedDevice(
            deviceID: dispatcherDeviceID, label: "Dispatcher", staticPublicKey: Data(),
            pairedAt: redrainTick, lastSeenAt: redrainTick, kind: .mac)]

        // The recording port has to be in place before the node is built, so install the override
        // now and bind it to B by object identity: this closure is one process-global consulted on
        // every `hydrangeaNodeForStart` in the whole bundle, including concurrent suites'.
        let runnerStore = b.store
        AppStore.hydrangeaNodeServerDependenciesOverride = { store, live in
            guard store === runnerStore else { return live }
            var dependencies = live
            dependencies.clientDependencies.castMigrationPort = RecordingCastMigrationPort(
                base: live.clientDependencies.castMigrationPort, recorder: recorder)
            return dependencies
        }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }

        let bNode = b.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await bNode.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        // The production runner seam, spelled the way `makeLive`'s `#else` leg spells it: no
        // escrow of either arity, so `producesProjectKeys` is false, custody can mint nothing, and
        // the only key source is the durable aggregate the vault merged.
        let runnerRoot = try Self.temporaryDirectory("provision-redrain-runner-store")
        defer { try? FileManager.default.removeItem(at: runnerRoot) }
        let runnerOwner = HydrangeaOwnerDeviceIDProvider()
        runnerOwner.install(runnerDeviceID)
        let runnerSeam = HydrangeaDurabilityEscrowSeam.runner(
            recoverGeneration: vault.custodyRecoveryGeneration)
        #expect(!runnerSeam.producesProjectKeys)
        // `durabilityRuntimeBox` is a plain actor `let`, so reading it off the node is itself an
        // actor hop; hoist it once rather than awaiting the same property on every use.
        let bBox = await bNode.durabilityRuntimeBox
        try await bBox.installIfNeeded(
            factory: .live, root: runnerRoot, escrow: runnerSeam, ownerDeviceID: runnerOwner)
        b.store.hydrangeaDurabilityPort = bNode.durabilityPort
        b.store.syncRunning = true
        b.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        // The production runner seam now starts custody latched. Exercise AppStore's real startup
        // reconstruction/release contract before treating this manually installed runtime as live.
        #expect(await b.store.retryProjectKeyQuarantineAtStartup())
        #expect(b.store.canMaterializeProjectsHere)

        // MARK: Dispatcher A — an enrolled project, a real capture, and a parked chat.

        let a = try await AppStoreHydrangeaFixture()
        defer { a.cleanup() }
        let cloneURL = try await a.repo.addPublishablePlaceholderOrigin(
            repository: "provision-redrain")
        a.store.syncHostName = "Dispatcher"
        a.store.syncHostID = dispatcherDeviceID
        a.store.hydrangeaOwnerDeviceIDProvider.install(dispatcherDeviceID)
        let project = try #require(await a.store.addProject(
            name: "Redrain sentinel", rootPath: a.repo.root, defaultBranch: "main"))
        let aNode = a.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await aNode.persistenceCoordinator.prepareAndRequireVerified(.serverPrerequisites))

        let producerRoot = try Self.temporaryDirectory("provision-redrain-producer-store")
        defer { try? FileManager.default.removeItem(at: producerRoot) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: producerRoot, ownerDeviceID: { dispatcherDeviceID })
        // The repo has a publishable `origin` (it must, or there is no clone arm to fall back to), and
        // the ship default admits only remote-less projects — so widen the policy rather than
        // strand the capture on `.projectContentPolicyExcluded`.
        service.projectContentPolicy = .allEnrolledProjects
        // Installed *before* the first capture: `custodyKeyEnsured` records the enrollment, and an
        // inventory bound afterwards would have missed the only event this project ever emits.
        service.installProjectKeyInventory(
            HydrangeaProjectKeyProducerInventory(root: producerRoot))
        // The same mapping `AppStore.hydrangeaProjectInput(for:)` performs, spelled out because
        // that helper is private: the capture must carry the project's *real* UUID, or the pin the
        // dispatcher hands out later would name a project the runner's custody never enrolled.
        let input = HydrangeaService.ProjectInput(
            uuid: UUID(uuidString: project.id.rawValue)
                ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
            displayName: project.name, rootPath: project.rootPath,
            defaultBranch: project.defaultBranch.value)
        await service.tick(sessions: [], projects: [input], now: redrainTick)

        let producerOwner = HydrangeaOwnerDeviceIDProvider()
        producerOwner.install(dispatcherDeviceID)
        var producerFactory = HydrangeaDurabilityRuntimeFactory { _, _, _ in service }
        producerFactory.projectMutationFence = await aNode.projectMutationFence
        let aBox = await aNode.durabilityRuntimeBox
        try await aBox.installIfNeeded(
            factory: producerFactory, root: producerRoot, escrow: .none,
            ownerDeviceID: producerOwner)
        await aBox.startProducing()
        a.store.hydrangeaDurabilityPort = aNode.durabilityPort
        a.store.syncRunning = true
        a.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)

        // A learns B from the paired roster and the live peer feed. Both halves matter: the
        // Welcome bit and projection readiness are re-derived from `meshPeers` inside
        // `attemptDispatch`, so a candidate handed in on the request alone is ineligible in every
        // tier.
        a.store.pairedDevices = [PairedDevice(
            deviceID: runnerDeviceID, label: "Cloud runner", staticPublicKey: Data(),
            pairedAt: redrainTick, lastSeenAt: redrainTick, kind: .cloud)]
        await a.store.applyMeshPeersForTesting([Self.materializing(MeshReadinessFixture.readyPeer(
            runnerDeviceID, label: "Cloud runner", kind: .cloud,
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true))])

        let parked = MeshDispatchRecord(
            id: "redrain-parked", projectID: project.id, message: "materialize me",
            model: "model", effort: "high", auto: false, createdAt: redrainTick)
        try await a.store.hydrangeaDispatchStore.enqueueMeshDispatch(parked)

        // MARK: Leg 1 — B's Welcome and first card carry no key, so the drain must clone.

        await bNode.publishPresenceNow()
        let coldCard = try #require(await recorder.lastPublishedCard())
        #expect(coldCard.canMaterializeProjects)
        #expect(coldCard.decryptableProjectKeyGenerations.isEmpty)

        let firstDrain = await Self.drain(aNode, store: a.store, against: coldCard)
        #expect(firstDrain.isEmpty)  // socket-free: the acquisition is ambiguous, nothing lands
        let clonePlan = try #require(
            try await Self.assignedRequest(a.store, recordID: parked.id))
        #expect(clonePlan.gitURL == cloneURL)
        #expect(clonePlan.materialize == nil)

        // The capture that just ran is what enrolled the key, so the producer bundle exists only
        // now — exactly the ordering a real first dispatch has.
        let pin = try #require(a.store.hydrangeaDispatchPinCache[project.id])
        let expectedPair = HydrangeaDecryptableProjectKey(
            projectUUID: pin.projectUUID, generation: max(pin.history.keyGeneration ?? 1, 1))

        // MARK: Leg 2 — deliver the sealed bundle through the real credential delegate.

        // A learns where to seal to the only way production ever learns it: from B's own
        // `credentialManifest`, which on a runner advertises the *vault's* key (slice-4 §3.3). Built
        // by B rather than by hand, so a regression that advertised the device sealing key again
        // would fail here instead of quietly producing ciphertext no runner can open.
        let runnerManifest = try #require(await b.store.credentialManifest(tombstones: []))
        #expect(runnerManifest.sealingPublicKey == vault.sealingPublicKey)
        await a.store.receiveCredentialManifest(runnerManifest, from: runnerDeviceID)

        // The bundle exists (the capture enrolled it), and the seal below re-reads this same one
        // out of A's durability runtime rather than being handed it.
        let bundle = try #require(
            await service.projectKeyBundle(producerDeviceID: dispatcherDeviceID))
        #expect(bundle.projects.contains { !$0.generations.isEmpty })
        let envelope = try #require(await Self.sealProjectKeys(from: a.store, to: vault))
        let beforeLanding = await recorder.events()
        await b.store.receiveCredentialProvision(envelope, from: dispatcherDeviceID)

        // Durable merge, then a *custody* read — not a vault read. The seam is the only thing
        // standing between the aggregate and the runtime, so reading through custody is what
        // proves it is wired.
        #expect(vault.projectKeyGenerations() == [expectedPair])
        let landedManifest = try #require(await b.store.credentialManifest(tombstones: []))
        #expect(landedManifest.landedProjectKeyRevisions?[dispatcherDeviceID]
            == bundle.producerRevision)
        let recovered = await bBox.withRuntime { runtime in
            await runtime.hydrangeaService?.custody.key(
                for: expectedPair.projectUUID, generation: expectedPair.generation) != nil
        }
        #expect(recovered == true)

        await hydrangeaWaitOrFail(
            outstanding: { "landing never published a card and requested a drain" },
            until: {
                let landed = await recorder.events().dropFirst(beforeLanding.count)
                return landed.contains(RedrainRecorder.Event.drained)
                    && landed.contains { if case .published = $0 { true } else { false } }
            })
        let landingEvents = Array(await recorder.events().dropFirst(beforeLanding.count))
        // §4.3: closing admission publishes a keyless card before landing suspends, then the
        // completed merge publishes the warm card before the drain. A drain requested before the
        // latter would rank this runner against the quarantine card and pass it over.
        let publishedIndices = landingEvents.indices.filter {
            if case .published = landingEvents[$0] { true } else { false }
        }
        let closedAt = try #require(publishedIndices.first)
        guard case .published(let closedCard) = landingEvents[closedAt] else { return }
        #expect(!closedCard.canMaterializeProjects)
        #expect(closedCard.decryptableProjectKeyGenerations.isEmpty)
        let publishedAt = try #require(publishedIndices.last)
        let drainedAt = try #require(
            landingEvents.firstIndex(of: RedrainRecorder.Event.drained))
        #expect(closedAt < publishedAt)
        #expect(publishedAt < drainedAt)
        guard case .published(let warmCard) = landingEvents[publishedAt] else { return }
        #expect(warmCard.decryptableProjectKeyGenerations == [expectedPair])
        // Published and folded locally as one card, so scoring here cannot diverge from the mesh.
        #expect(b.store.runnerPresenceByHost[runnerDeviceID] == warmCard)

        // MARK: Leg 3 — the same drain now reaches the materializer arm.

        try await Self.repark(a.store, parked)
        let secondDrain = await Self.drain(aNode, store: a.store, against: warmCard)
        #expect(secondDrain.isEmpty)
        let materializePlan = try #require(
            try await Self.assignedRequest(a.store, recordID: parked.id))
        #expect(materializePlan.gitURL.isEmpty)
        let materialize = try #require(materializePlan.materialize)
        #expect(materialize.pin == pin)

        // MARK: Leg 4 — the identical bundle closes/reopens admission without redraining.

        // A drain re-run left over from the legs above (requested again during a drain, or
        // waiting behind a dispatch operation) passes its parked check, since the record is
        // parked, and would log `.drained` inside the replay window: let B's scheduling go idle.
        await hydrangeaWaitOrFail(
            outstanding: { "B still has a drain running or a re-run pending before the replay" },
            until: { await dispatchDrainIsIdle(bNode) })
        let beforeReplay = await recorder.events()
        await b.store.receiveCredentialProvision(envelope, from: dispatcherDeviceID)
        // Landing must close synchronously before it can await or know the sealed record is a
        // replay. It therefore publishes the closed card and the restored live card, but an
        // unchanged merge still must not redrain parked work.
        let replayEvents = Array((await recorder.events()).dropFirst(beforeReplay.count))
        #expect(!replayEvents.contains(RedrainRecorder.Event.drained))
        let replayCards = replayEvents.compactMap { event -> RunnerPresence? in
            guard case .published(let card) = event else { return nil }
            return card
        }
        #expect(replayCards.first?.canMaterializeProjects == false)
        #expect(replayCards.first?.decryptableProjectKeyGenerations.isEmpty == true)
        #expect(replayCards.last == warmCard)
        #expect(vault.projectKeyGenerations() == [expectedPair])

        // MARK: Leg 5 — a tombstone removes the pair before the next drain.

        let revokeLease = try #require(a.store.beginProjectMaterializationLease())
        let revokingTask = Task { @MainActor in
            await a.store.revokeHydrangeaProjectKeys(
                projectUUID: pin.projectUUID, throughGeneration: 1)
        }
        #expect(await hydrangeaEventually(timeout: .seconds(5)) {
            do {
                try revokeLease.token.checkpoint()
                return false
            } catch {
                return true
            }
        })
        #expect(!a.store.canMaterializeProjectsHere)
        a.store.finishProjectMaterializationLease(revokeLease)
        #expect(await revokingTask.value)
        let revoking = try #require(
            await service.projectKeyBundle(producerDeviceID: dispatcherDeviceID))
        #expect(revoking.projects.allSatisfy { $0.generations.isEmpty })
        await b.store.receiveCredentialProvision(
            try #require(await Self.sealProjectKeys(from: a.store, to: vault)),
            from: dispatcherDeviceID)

        await hydrangeaWaitOrFail(
            outstanding: { "the revoke never republished presence" },
            until: {
                await recorder.lastPublishedCard()?
                    .decryptableProjectKeyGenerations.isEmpty == true
            })
        #expect(vault.projectKeyGenerations().isEmpty)
        let revokedManifest = try #require(await b.store.credentialManifest(tombstones: []))
        #expect(revokedManifest.landedProjectKeyRevisions?[dispatcherDeviceID]
            == revoking.producerRevision)
        // Purged from custody, not merely from the vault: the cached copy and the
        // generation-qualified file both have to go, or the card would keep answering for a
        // generation this runner has been cut off from.
        let stillRecovers = await bBox.withRuntime { runtime in
            await runtime.hydrangeaService?.custody.key(
                for: expectedPair.projectUUID, generation: expectedPair.generation) != nil
        }
        #expect(stillRecovers == false)

        let revokedCard = try #require(await recorder.lastPublishedCard())
        try await Self.repark(a.store, parked)
        let thirdDrain = await Self.drain(aNode, store: a.store, against: revokedCard)
        #expect(thirdDrain.isEmpty)
        let revertedPlan = try #require(
            try await Self.assignedRequest(a.store, recordID: parked.id))
        #expect(revertedPlan.gitURL == cloneURL)
        #expect(revertedPlan.materialize == nil)

        await aNode.cancelDispatchScheduling()
        await bNode.cancelDispatchScheduling()
    }

    // MARK: - Drain plumbing

    /// One drain of A's durable queue against exactly `card`.
    ///
    /// The contexts come from the app's own builder, so the chat carries the real descriptor,
    /// clone URL, and reveal flag. It carries no `context`, though, and A has no socket — so with
    /// nothing re-wrapped, `dispatchCandidates` and `chat.context?.candidates` are both empty and
    /// the ranker sees no mesh at all. Re-wrapping supplies the one candidate under test and
    /// leaves the other fifteen fields exactly as the app built them; the four materialization
    /// fields are replaced wholesale by the recapture inside the drain.
    private static func drain(
        _ node: HydrangeaNode, store: AppStore, against card: RunnerPresence
    ) async -> [HydrangeaQueuedDispatchResolution] {
        let context = HydrangeaDispatchContext(
            candidates: [HydrangeaDispatchCandidate(
                hostID: runnerDeviceID, presence: card, live: true,
                canAcknowledgeDispatch: true)],
            excludedHostIDs: [],
            originDeviceID: dispatcherDeviceID)
        let contexts = await store.nodeQueuedDispatchContexts().map { queued in
            HydrangeaQueuedDispatchContext(
                recordID: queued.recordID,
                chat: HydrangeaChatDispatch(
                    projectID: queued.chat.projectID,
                    projectName: queued.chat.projectName,
                    project: queued.chat.project,
                    cloneURL: queued.chat.cloneURL,
                    cloneBranch: queued.chat.cloneBranch,
                    message: queued.chat.message,
                    model: queued.chat.model,
                    effort: queued.chat.effort,
                    auto: queued.chat.auto,
                    reveal: queued.chat.reveal,
                    sshOverCloudflared: queued.chat.sshOverCloudflared,
                    context: context,
                    projectUUID: queued.chat.projectUUID,
                    headBranch: queued.chat.headBranch,
                    materializationPin: queued.chat.materializationPin,
                    hasDurableHeads: queued.chat.hasDurableHeads))
        }
        return await node.drainParkedDispatches(contexts: contexts)
    }

    /// The acquisition request the drain actually sent, read back off the sticky assignment.
    ///
    /// With no socket every `sendAcquisition` throws `meshOffline`, so `performAcquisition` reports
    /// `.ambiguous` and `attemptDispatch` returns nil — but only *after* persisting the request it
    /// sent, which is precisely the arm the ranker chose. That persisted row is the oracle here:
    /// a nonempty `gitURL` with no `materialize` is the clone tier, an empty one with a
    /// `materialize` source is the materializer tier.
    private static func assignedRequest(
        _ store: AppStore, recordID: String
    ) async throws -> WireCreateProjectRequest? {
        try await store.hydrangeaDispatchStore.queuedMeshDispatches()
            .first { $0.id == recordID }?.assignedCreateRequest
    }

    /// Replace the row with a pristine copy so the next drain reranks instead of reconciling.
    ///
    /// An assigned row is stuck to its host by design (§4.2) and no later drain may rerank it. In
    /// production the sticky assignment is cleared by `clearStickyAssignment` when the journal
    /// returns something terminal for that one side effect; there is no journal here, so the test
    /// re-parks the same intent by hand.
    private static func repark(_ store: AppStore, _ record: MeshDispatchRecord) async throws {
        try await store.hydrangeaDispatchStore.removeMeshDispatch(id: record.id)
        try await store.hydrangeaDispatchStore.enqueueMeshDispatch(record)
    }

    // MARK: - Fixture helpers

    private static func temporaryDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Seal the dispatcher's producer bundle exactly the way a Mac answering `credentialNeeded` on
    /// an **authenticated** connection does: through `AppStore`'s real seal delegate, so the
    /// authorization a need can no longer buy for itself is genuinely exercised (slice-4 §3.3).
    /// Nothing here injects a bundle or picks a recipient key — the store reads the bundle out of
    /// its own durability runtime, and the only reason this need's key is honoured is that the
    /// caller first handed `store` the runner's own manifest.
    ///
    /// The need names one kind on purpose rather than asking the vault what it is missing:
    /// `missingKinds()` would put the host's real Claude login, GitHub token, and API-key
    /// environment on the list, and `CredentialProvider.plaintext` would then read them.
    private static func sealProjectKeys(
        from store: AppStore, to vault: RunnerCredentialVault
    ) async -> SealedCredentialEnvelope? {
        await store.sealCredentials(
            for: WireCredentialNeed(
                kinds: [.hydrangeaProjectKeyBundle],
                sealingPublicKey: vault.sealingPublicKey),
            requestedBy: runnerDeviceID, kind: .cloud, tombstones: [])
    }

    /// The Welcome half of the materialize pair — the receive-direction bit, learned from the
    /// connection rather than from the presence card.
    private static func materializing(
        _ peer: PeerClient.PeerPresence
    ) -> PeerClient.PeerPresence {
        var peer = peer
        peer.canMaterializeProjects = true
        return peer
    }
}

/// Whether `node` has no drain task running and no re-run pending (`dispatchDrainRequestedAgain`,
/// `dispatchDrainAwaitsOperation`): the wait before Leg 4's replay window. One read of the node's
/// `dispatchDrainIsIdle`, so a re-run cannot start and finish between separate reads.
private func dispatchDrainIsIdle(_ node: HydrangeaNode) async -> Bool {
    await node.dispatchDrainIsIdle
}

/// Everything the node published or asked for, in one ordered sequence.
///
/// Two independent counters would prove that a card was published and a drain requested; only a
/// single sequence proves the §4.3 ordering between them.
private actor RedrainRecorder {
    enum Event: Equatable {
        case published(RunnerPresence)
        case drained
    }

    private var recorded: [Event] = []

    func note(_ event: Event) { recorded.append(event) }
    func events() -> [Event] { recorded }

    func lastPublishedCard() -> RunnerPresence? {
        recorded.reversed().compactMap {
            if case .published(let card) = $0 { return card }
            return nil
        }.first
    }
}

/// The live cast-migration port with two taps on it. Everything is forwarded, so B keeps its real
/// presence fold, its real queue, and its real cast ingress.
private struct RecordingCastMigrationPort: HydrangeaNodeCastMigrationPort {
    let base: any HydrangeaNodeCastMigrationPort
    let recorder: RedrainRecorder

    func subscriptionCursors() async -> [CastCursor] {
        await base.subscriptionCursors()
    }

    func runnerPresenceSnapshot() async -> [String: RunnerPresence] {
        await base.runnerPresenceSnapshot()
    }

    func publishRunnerPresence(_ presence: RunnerPresence) async {
        await recorder.note(.published(presence))
        await base.publishRunnerPresence(presence)
    }

    /// The drain's first act, and the only observation point that does not require a socket:
    /// `requestDispatchDrain` spawns a detached task whose first call is right here.
    func queuedDispatchContexts() async -> [HydrangeaQueuedDispatchContext] {
        await recorder.note(.drained)
        return await base.queuedDispatchContexts()
    }

    func didResolveQueuedDispatches(_ resolutions: [HydrangeaQueuedDispatchResolution]) async {
        await base.didResolveQueuedDispatches(resolutions)
    }

    func ingest(_ event: PeerClient.PeerCastEvent, from deviceID: String) async {
        await base.ingest(event, from: deviceID)
    }
}

/// Apply a fake roster through both steps of the live peer feed. Re-declared here rather than
/// shared: the copy in `AppStoreMeshDispatchOfferTests` is fileprivate on purpose, and the Phase-3
/// audit keeps `Support.swift` down to the one shared READY-presence builder.
@MainActor
private extension AppStore {
    func applyMeshPeersForTesting(
        _ peers: [PeerClient.PeerPresence], timeoutMs: Int = 8000
    ) async {
        setMeshPeersForTesting(peers)
        await projectionFoldPeers(peers)
        let expected = Set(
            peers.filter { $0.connected && $0.deviceID != projectionLocalHostID }.map(\.deviceID))
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            await projectionPublish()
            let actual = Set(projection.hosts
                .filter { $0.id != projectionLocalHostID }.map(\.id))
            if actual == expected { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}
#endif
