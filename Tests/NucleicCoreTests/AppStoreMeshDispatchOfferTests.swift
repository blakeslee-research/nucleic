import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh

@testable import HydrangeaNode
@testable import NucleicCore

/// The composer's Here/Hydrangea destination control is shown iff `meshDispatchOfferable`, and the
/// send path routes a mesh pick on the same predicate. These pin the split between "a mesh exists"
/// (offer the choice) and "a dispatch would land right now" (`meshDispatchPossible`, advisory only)
/// — collapsing the two is what made the control disappear from the composer.
@MainActor
@Suite("Hydrangea destination offer", .serialized, .isolatedContainerSettings)
struct AppStoreMeshDispatchOfferTests {
    private func makeStore(repo: GitTestRepo, tick: Date) throws -> AppStore {
        AppStore(
            database: try GRDBMetadataStore(path: nil),
            worktrees: GitWorktreeManager(now: { tick }),
            transcriptsDir: URL(fileURLWithPath: (repo.container as NSString)
                .appendingPathComponent("transcripts")),
            now: { tick }
        ) { _ in
            ScriptedBackend { emitter, _ in
                emitter.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        }
    }

    private func pairedMac(_ id: String, _ label: String, at tick: Date) -> PairedDevice {
        PairedDevice(
            deviceID: id, label: label, staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .mac)
    }

    /// A live peer that advertises unified-projection readiness (§10.7). `meshDispatchCandidates`
    /// is gated on it since Phase 3 — a Mac whose rows we're hard-blocking would swallow the
    /// dispatched chat — so a fixture that predates the gate scores an empty mesh and stops
    /// exercising the ranking these tests are about.
    private func livePeer(_ id: String, _ label: String) -> PeerClient.PeerPresence {
        MeshReadinessFixture.readyPeer(
            id, label: label,
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true)
    }

    /// A host that is free but simply hasn't cloned the repository yet. `MeshDispatchScorer.rank`
    /// accepts it as a **cloner** whenever a clone URL exists and it advertises `canCreateProjects`
    /// — `HydrangeaNodeDispatch.attemptDispatch` sends `createProject` and then starts the chat —
    /// so the composer must offer it. Until 2026-09-03 the gate asked only whether some card
    /// *held* the repo, which greyed the row out on a mesh that would have taken the chat happily
    /// and blamed it on nobody being free.
    @Test func aFreeHostThatDoesNotHoldTheRepoLandsAsACloner() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(name: "Cloner sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        // The identity the presence publisher caches: this repo has an origin, so a dispatch has
        // something to hand a cloner. The *clone URL* is what carries that — `rank` consults it
        // (only for nil-ness), never the normalized fingerprint, which is a comparison key with the
        // scheme deliberately stripped off and so can't be handed to `git clone` (§2.2).
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value,
            cloneURL: "https://example.com/sentinel/repo.git")
        // Free, willing, and holding nothing — a bare runner.
        func bareHost(canCreateProjects: Bool) -> RunnerPresence {
            RunnerPresence(
                hostName: "Peer sentinel", kind: .mac, canRunAgents: true,
                acceptsMeshDispatch: true, activeSessionCount: 0, maxConcurrent: 4,
                backends: [], projects: [], canCreateProjects: canCreateProjects, updatedAt: tick)
        }
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: true)
        await store.applyMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])

        #expect(store.meshDispatchAvailable(for: project))
        #expect(store.meshDispatchPossible(for: project))
        // Named, so the composer can say the first send waits on a clone — and why Hydrangea
        // couldn't be used instead: nothing has been captured for this project yet.
        #expect(
            store.meshDispatchOutlook(for: project)
                == .cloner(hostName: "Peer sentinel", hydrangeaBlocker: .noDurableProjectState))

        // A host that can't create projects is not a cloner — nothing would land on it. The project
        // itself is fine (it has a clone route), so the honest reason is about the mesh.
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: false)
        #expect(store.meshDispatchOutlook(for: project) == .unavailable(reason: .noFreeHost))
        store.runnerPresenceByHost["peer-sentinel"] = bareHost(canCreateProjects: true)

        // Neither is a project with nothing to clone *from*: a repo with no origin remote can only
        // ever run where it already exists, which is the phone's holders-only case. With no pin
        // captured for it either, the reason is the project's, not the mesh's (§8 precedence).
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .noDurableProjectState))
    }

    // MARK: - Materialization (§10.2)

    @Test func aColdPreviewWarmsFromDurableWriterLaneHeads() async throws {
        let durableRepo = try await GitTestRepo()
        let emptyRepo = try await GitTestRepo()
        defer {
            durableRepo.cleanup()
            emptyRepo.cleanup()
        }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: durableRepo, tick: tick)
        let durable = try #require(await store.addProject(
            name: "Durable sentinel", rootPath: durableRepo.root, defaultBranch: "main"))
        let empty = try #require(await store.addProject(
            name: "Empty sentinel", rootPath: emptyRepo.root, defaultBranch: "main"))
        func input(_ project: Project) -> HydrangeaService.ProjectInput {
            HydrangeaService.ProjectInput(
                uuid: UUID(uuidString: project.id.rawValue)
                    ?? HydrangeaService.derivedUUID(fromLegacyID: project.id.rawValue),
                displayName: project.name, rootPath: project.rootPath,
                defaultBranch: project.defaultBranch.value)
        }

        let hydrangeaRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-preview-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: hydrangeaRoot) }
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: hydrangeaRoot, ownerDeviceID: { "self-sentinel" })
        await service.tick(sessions: [], projects: [input(durable)], now: tick)
        // Refresh only the inventory: the second project is known but has no project-content heads.
        await service.tickSessions(
            [], projects: [input(durable), input(empty)], now: tick.addingTimeInterval(1))
        let pin = try #require(try await service.existingDurablePin(for: input(durable)))

        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("self-sentinel")
        let box = HydrangeaDurabilityRuntimeBox()
        try await box.installIfNeeded(
            factory: HydrangeaDurabilityRuntimeFactory { _, _, _ in service },
            root: hydrangeaRoot, escrow: .none, ownerDeviceID: owner)
        await box.startProducing()
        store.hydrangeaDurabilityPort = HydrangeaNodeDurabilityPort(runtimeBox: box)
        store.syncHostID = "self-sentinel"
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: true,
            custody: [HydrangeaDecryptableProjectKey(
                projectUUID: pin.projectUUID, generation: 1)])
        await store.applyMeshPeersForTesting([
            Self.materializing(livePeer("peer-sentinel", "Peer sentinel"))
        ])

        #expect(store.hydrangeaDispatchPinCache.isEmpty)
        _ = await store.presenceCard()
        #expect(store.hydrangeaDispatchPinCache[durable.id] == pin)
        #expect(store.meshDispatchOutlook(for: durable)
            == .materializer(hostName: "Peer sentinel"))
        #expect(store.hydrangeaDispatchPinCache[empty.id] == nil)
        #expect(store.meshDispatchOutlook(for: empty)
            == .unavailable(reason: .noDurableProjectState))
    }

    /// A completed pin for a no-remote project: the dispatch that carries it needs a host which
    /// advertises *both* materialization bits — the policy bit on the presence card and the
    /// receive-direction bit from the Welcome — and custody of every key generation the pin's two
    /// lanes name. All three present, the composer names a **materializer**; any one missing and
    /// there is no route at all (nothing to clone from) — not "no free host", because a host *is*
    /// free and booting another changes nothing. Which one is missing is said precisely: a missing
    /// bit is Hydrangea not being ready there, a missing key is `noDecryptingHost`.
    @Test func aPinnedProjectOnAnExactKeyCapableMacIsAMaterializer() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Materializer sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        // Local-only: no origin remote, so no clone URL — materialization is the only acquisition
        // that can put this repo on another Mac.
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        let pin = Self.pin(headBranch: project.defaultBranch.value)
        store.hydrangeaDispatchPinCache[project.id] = pin
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: true,
            custody: [HydrangeaDecryptableProjectKey(projectUUID: pin.projectUUID, generation: 1)])
        await store.applyMeshPeersForTesting([
            Self.materializing(livePeer("peer-sentinel", "Peer sentinel"))
        ])

        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Peer sentinel"))
        #expect(store.meshDispatchAvailable(for: project))

        // Welcome bit absent (a peer that predates the capability): out of the tier entirely.
        // It holds the key, so blaming decryption (the pre-2026-10-02 answer) was wrong.
        store.setMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .hydrangeaNotReady(hostName: "Peer sentinel")))
        store.setMeshPeersForTesting([
            Self.materializing(livePeer("peer-sentinel", "Peer sentinel"))
        ])

        // Presence-card policy bit absent: same answer, from the other half of the pair.
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: false,
            custody: [HydrangeaDecryptableProjectKey(projectUUID: pin.projectUUID, generation: 1)])
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .hydrangeaNotReady(hostName: "Peer sentinel")))

        // Both bits, no custody read: capability without the key is still no route (§2.1).
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: true, custody: [])
        #expect(
            store.meshDispatchOutlook(for: project) == .unavailable(reason: .noDecryptingHost))
    }

    /// The incident of 2026-10-02: every real Mac holds other repositories, and any one of them used
    /// to read as an identity conflict. A no-remote project then showed "no host can decrypt" and a
    /// cloneable one "will clone". An unrelated project must not block; a genuinely contradicting
    /// one must, and must be named as what it is rather than as a key problem.
    @Test func onlyAContradictingLocalProjectBlocksMaterializationAndIsNamed() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Identity sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        let descriptor = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value)
        store.projectDescriptorCache[project.id] = descriptor
        let pin = Self.pin(headBranch: project.defaultBranch.value)
        store.hydrangeaDispatchPinCache[project.id] = pin
        let custody = [HydrangeaDecryptableProjectKey(projectUUID: pin.projectUUID, generation: 1)]
        func peerHolding(_ local: ProjectDescriptor) -> RunnerPresence {
            Self.host(
                "Peer sentinel", at: tick, canMaterializeProjects: true, custody: custody,
                projects: [local])
        }
        await store.applyMeshPeersForTesting([
            Self.materializing(livePeer("peer-sentinel", "Peer sentinel"))
        ])

        // An unrelated repository on the peer: different root, different remote.
        store.runnerPresenceByHost["peer-sentinel"] = peerHolding(ProjectDescriptor(
            projectID: ProjectID(rawValue: "unrelated"), name: "Other",
            rootCommitSHA: "other-root", normalizedRemote: "example.com/other/repo",
            defaultBranch: "main"))
        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Peer sentinel"))

        // A real contradiction: this project's remote under a different root commit.
        store.runnerPresenceByHost["peer-sentinel"] = peerHolding(ProjectDescriptor(
            projectID: ProjectID(rawValue: "imposter"), name: "Imposter",
            rootCommitSHA: "other-root", normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: "main"))
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .identityConflict(hostName: "Peer sentinel")))

        // With a clone URL, the contradiction is why the last resort is a clone.
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value,
            cloneURL: "https://example.com/sentinel/repo.git")
        #expect(
            store.meshDispatchOutlook(for: project)
                == .cloner(
                    hostName: "Peer sentinel",
                    hydrangeaBlocker: .identityConflict(hostName: "Peer sentinel")))
    }

    /// Hydrangea is the backbone: a cloneable project previews the materializer a send would reach
    /// after asking to share the key, instead of "will clone". Until 2026-10-02 the preview counted
    /// only consented Macs when a clone URL existed, so it promised a clone the send would not make.
    @Test func aCloneableProjectPreviewsTheKeyShareableMaterializer() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        defer { store.projectKeySharingGrants = [:] }
        let project = try #require(
            await store.addProject(
                name: "Backbone sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.projectKeySharingGrants = [:]
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value,
            cloneURL: "https://example.com/sentinel/repo.git")
        let pin = Self.pin(headBranch: project.defaultBranch.value)
        store.hydrangeaDispatchPinCache[project.id] = pin
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: true, custody: [])
        await store.applyMeshPeersForTesting([
            Self.materializing(livePeer("peer-sentinel", "Peer sentinel"))
        ])
        await store.receiveCredentialManifest(
            CredentialManifest(sealingPublicKey: Data(repeating: 7, count: 32)),
            from: "peer-sentinel")

        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Peer sentinel"))
        // Declined for this project: the send won't share, so the clone really is the answer.
        store.recordProjectKeySharing(
            .decline, deviceID: "peer-sentinel", projectUUID: pin.projectUUID)
        #expect(
            store.meshDispatchOutlook(for: project)
                == .cloner(hostName: "Peer sentinel", hydrangeaBlocker: .noDecryptingHost))
    }

    /// The composer ranks with the last heads evidence a probe folded for the exact pin, so it names
    /// the host a send would pick: the one already holding the project's shards, even when it is
    /// busier. Evidence for an older pin is never applied to a newer one.
    @Test func thePreviewPrefersTheHostAlreadyHoldingTheShards() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Residency sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [
            pairedMac("host-a-idle", "Idle host", at: tick),
            pairedMac("host-b-mirror", "Mirror host", at: tick),
        ]
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        let pin = Self.pin(headBranch: project.defaultBranch.value)
        store.hydrangeaDispatchPinCache[project.id] = pin
        let custody = [HydrangeaDecryptableProjectKey(projectUUID: pin.projectUUID, generation: 1)]
        store.runnerPresenceByHost["host-a-idle"] = Self.host(
            "Idle host", at: tick, canMaterializeProjects: true, custody: custody)
        store.runnerPresenceByHost["host-b-mirror"] = Self.host(
            "Mirror host", at: tick, canMaterializeProjects: true, custody: custody,
            activeSessionCount: 3)
        await store.applyMeshPeersForTesting([
            Self.materializing(livePeer("host-a-idle", "Idle host")),
            Self.materializing(livePeer("host-b-mirror", "Mirror host")),
        ])

        // No evidence yet: load decides.
        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Idle host"))

        var evidence = HydrangeaPinPlacementEvidence()
        evidence.residency = ["host-b-mirror": .complete]
        store.hydrangeaPlacementPreview[pin.projectUUID] = HydrangeaPlacementPreview(
            pin: pin, evidence: evidence, observedAt: Date())
        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Mirror host"))

        // Evidence folded for another pin says nothing about this one.
        let newer = HydrangeaMaterializationPin(
            sourceDeviceID: pin.sourceDeviceID, projectUUID: pin.projectUUID,
            history: HydrangeaPinnedHead(
                projectUUID: pin.projectUUID, stream: .history, writerDeviceID: "self-sentinel",
                manifestID: "manifest-history-newer", ownerGeneration: 1, snapshotSeq: 8,
                keyGeneration: 1),
            rootCheckout: pin.rootCheckout, branches: pin.branches,
            headBranch: pin.headBranch, headTipSHA: pin.headTipSHA)
        store.hydrangeaDispatchPinCache[project.id] = newer
        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Idle host"))
    }

    /// §8's five reasons, each reachable and each distinct. Collapsing them to one disabled row is
    /// the failure mode this pins: "no host is free" sends the user to boot a Mac, which fixes
    /// exactly one of these five and is actively misleading for the other four.
    @Test func eachUnavailableReasonIsDistinguishable() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Reason sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [pairedMac("peer-sentinel", "Peer sentinel", at: tick)]
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: false, custody: [])
        await store.applyMeshPeersForTesting([livePeer("peer-sentinel", "Peer sentinel")])

        func descriptor(remote: String?, clone: String?) -> ProjectDescriptor {
            ProjectDescriptor(
                projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
                normalizedRemote: remote, defaultBranch: project.defaultBranch.value,
                cloneURL: clone)
        }
        func reason(_ project: Project) -> MeshDispatchUnavailableReason? {
            guard case .unavailable(let reason) = store.meshDispatchOutlook(for: project) else {
                return nil
            }
            return reason
        }

        // 1. An origin with no publishable clone route and no cached refusal is a momentary
        //    absence, not a policy fact — the obsolete "remote implies content-policy-excluded"
        //    heuristic is gone, so this reads the same as "nothing captured yet".
        store.projectDescriptorCache[project.id] = descriptor(
            remote: "example.com/sentinel/repo", clone: nil)
        #expect(reason(project) == .noDurableProjectState)

        // 2. Not enrolled, nothing to clone: an archived project can't be captured at all.
        store.projectDescriptorCache[project.id] = descriptor(remote: nil, clone: nil)
        let archived = Project(
            id: project.id, name: project.name, rootPath: project.rootPath,
            defaultBranch: project.defaultBranch, createdAt: tick, archivedAt: tick)
        #expect(reason(archived) == .unenrolledWithoutClone)

        // 3. Enrolled, local-only, but nothing durable has been captured for it yet.
        #expect(reason(project) == .noDurableProjectState)

        // 4. A durable pin exists and hosts are free — none can read the key or materialize.
        let pin = Self.pin(headBranch: project.defaultBranch.value)
        store.hydrangeaDispatchPinCache[project.id] = pin
        #expect(reason(project) == .noDecryptingHost)

        // 5. Cloneable, but nothing on the mesh will take it: the only reason a fresh host fixes.
        store.hydrangeaDispatchPinCache[project.id] = nil
        store.projectDescriptorCache[project.id] = descriptor(
            remote: "example.com/sentinel/repo", clone: "https://example.com/sentinel/repo.git")
        store.runnerPresenceByHost["peer-sentinel"] = nil
        #expect(reason(project) == .noFreeHost)

        // 6. The capture barrier's real policy refusal — cached by
        //    `captureProjectPinForDispatch`, not inferred from having an origin — is a durable
        //    project fact and stays the reason even with no clone route.
        store.projectDescriptorCache[project.id] = descriptor(remote: nil, clone: nil)
        store.hydrangeaDispatchProjectRefusal[project.id] = .projectContentPolicyExcluded
        #expect(reason(project) == .projectContentPolicyExcluded)

        // 7. Same for an outgrown capture budget, with no safe URL to fall back to.
        store.hydrangeaDispatchProjectRefusal[project.id] = .captureBudgetExceeded
        #expect(reason(project) == .captureBudgetExceeded)

        // 8. Budget exceeded, but the project has a safe clone URL and a host willing to clone —
        //    the fallback wins, so this previews `.cloner` rather than the budget refusal — and
        //    names the refusal as the reason Hydrangea couldn't be used.
        store.projectDescriptorCache[project.id] = descriptor(
            remote: "example.com/sentinel/repo", clone: "https://example.com/sentinel/repo.git")
        store.runnerPresenceByHost["peer-sentinel"] = Self.host(
            "Peer sentinel", at: tick, canMaterializeProjects: false, custody: [])
        #expect(
            store.meshDispatchOutlook(for: project)
                == .cloner(hostName: "Peer sentinel", hydrangeaBlocker: .captureBudgetExceeded))
        store.hydrangeaDispatchProjectRefusal[project.id] = nil
        store.runnerPresenceByHost["peer-sentinel"] = nil
    }

    // MARK: - Welcome capability fold

    @Test func localMaterializationCapabilityRequiresTheWholeRuntime() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        store.syncRunning = true
        store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        #expect(!store.canMaterializeProjectsHere) // no node, fence, port, or service

        _ = store.hydrangeaNodeForStart(additionalListeners: [])
#if os(macOS) || os(Linux)
        #expect(store.canMaterializeProjectsHere)
#else
        #expect(!store.canMaterializeProjectsHere)
#endif
        let lifecycleOwner = store.beginProjectKeyLifecycleTransaction("capability-test")
        #expect(!store.canMaterializeProjectsHere)
        await store.finishProjectKeyLifecycleTransactionAndRecompute(lifecycleOwner)
#if os(macOS) || os(Linux)
        #expect(store.canMaterializeProjectsHere)
#else
        #expect(!store.canMaterializeProjectsHere)
#endif
        store.syncRunning = false
        #expect(!store.canMaterializeProjectsHere)
        store.syncRunning = true
        store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(state: .off)
        #expect(!store.canMaterializeProjectsHere)
        store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: nil)
        #expect(!store.canMaterializeProjectsHere)
    }

    @Test func publishableCloneURLsRejectGitRemoteHelpersAndOptions() {
        #expect(AppStore.publishableCloneURL(
            "https://user:secret@example.test/repo.git?token=secret#fragment")
            == "https://example.test/repo.git")
        #expect(AppStore.publishableCloneURL("git@example.test:org/repo.git")
            == "example.test:org/repo.git")
        #expect(AppStore.publishableCloneURL("ext::sh -c payload") == nil)
        #expect(AppStore.publishableCloneURL("-uhoh") == nil)
        #expect(AppStore.publishableCloneURL("ftp://example.test/repo.git") == nil)
    }

    /// `canMaterializeProjects` reaches the scorer's tier-1 gate only if every fold on the way
    /// copies it. The wire hop is pinned by the DTO fixtures; this pins the two Swift-side folds,
    /// which a field-by-field initializer silently drops the moment someone adds a member above the
    /// new one. Omission stays false, so a peer that predates the capability is never mistaken for
    /// one that has it.
    @Test func theWelcomeCapabilitySurvivesBothHalvesOfThePeerFold() async throws {
        // Node → app: the presence the client builds from the Welcome becomes a MeshPeer.
        #expect(MeshPeer(Self.materializing(livePeer("peer-a", "Peer A"))).canMaterializeProjects)
        #expect(!MeshPeer(livePeer("peer-a", "Peer A")).canMaterializeProjects)

        // A peer whose Welcome predated the key decodes to false rather than to nothing.
        let legacy = #"{"canAcknowledgeDispatch":false,"canReceiveSessionTransfer":false,"# +
            #""connected":true,"deviceID":"peer-old","kind":"mac","label":"Old Peer","# +
            #""remotePeers":[],"sessions":[]}"#
        let decoded = try JSONDecoder().decode(MeshPeer.self, from: Data(legacy.utf8))
        #expect(!decoded.canMaterializeProjects)
    }

    // MARK: - Fixtures

    /// A completed two-lane pin. Both lanes share generation 1, so one advertised custody entry
    /// satisfies the pin — the shape a first capture of a local-only project produces.
    private static func pin(headBranch: String) -> HydrangeaMaterializationPin {
        let projectUUID = UUID(uuidString: "6C3F3B2A-0000-4000-8000-00000000A1B2")!
        func head(_ stream: HydrangeaStreamKind, _ seq: UInt64) -> HydrangeaPinnedHead {
            HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: stream, writerDeviceID: "self-sentinel",
                manifestID: "manifest-\(stream.rawValue)", ownerGeneration: 1, snapshotSeq: seq,
                keyGeneration: 1)
        }
        return HydrangeaMaterializationPin(
            sourceDeviceID: "self-sentinel", projectUUID: projectUUID,
            history: head(.history, 7), rootCheckout: head(.worktreeSnapshot, 7),
            branches: [HydrangeaPinnedBranch(
                ref: "refs/heads/\(headBranch)", tipSHA: "tip-sentinel")],
            headBranch: headBranch, headTipSHA: "tip-sentinel")
    }

    /// A free Mac holding nothing, varying only the two facts materialization turns on.
    private static func host(
        _ name: String, at tick: Date, canMaterializeProjects: Bool,
        custody: [HydrangeaDecryptableProjectKey], kind: PeerKind = .mac,
        projects: [ProjectDescriptor] = [], activeSessionCount: Int = 0
    ) -> RunnerPresence {
        RunnerPresence(
            hostName: name, kind: kind, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: activeSessionCount, maxConcurrent: 4, backends: [],
            projects: projects,
            canCreateProjects: true, updatedAt: tick,
            canMaterializeProjects: canMaterializeProjects,
            decryptableProjectKeyGenerations: custody)
    }

    /// The Welcome half of the pair — the receive-direction bit, learned from the connection rather
    /// than the presence card.
    private static func materializing(
        _ peer: PeerClient.PeerPresence
    ) -> PeerClient.PeerPresence {
        var peer = peer
        peer.canMaterializeProjects = true
        return peer
    }
}

/// Apply the fake roster through both steps of the live peer feed. Kept in this fixture file so
/// `Support.swift` contains only the shared READY-presence builder requested by the Phase-3 audit.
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
