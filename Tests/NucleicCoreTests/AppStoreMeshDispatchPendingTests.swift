import Foundation
import Testing
import NucleicProjection
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh
import HydrangeaContinuity
import HydrangeaNode

@testable import NucleicCore

/// The §4.1 capture barrier and the placeholder card it runs behind.
///
/// A Hydrangea send used to show nothing until the node answered. Slice 3 puts real work in front
/// of that call — the barrier fences the project and produces its lane heads — so the card is
/// opened *first* and then walked through the phases the dispatch is actually in. These pin the
/// three things that make the card honest: the phase copy says what is happening and where, the
/// barrier's typed refusals keep their distinct meanings, and a capture that proves a project can
/// no longer produce a pin invalidates the preview instead of leaving it promising a materializer.
@MainActor
@Suite("Hydrangea dispatch pending card", .serialized, .isolatedContainerSettings)
struct AppStoreMeshDispatchPendingTests {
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

    private func card(
        _ projectID: ProjectID, at tick: Date,
        phase: HydrangeaDispatchPlaceholderPhase = .waiting,
        hostName: String? = nil, failure: String? = nil
    ) -> PendingHydrangeaDispatch {
        PendingHydrangeaDispatch(
            id: "pending-sentinel", projectID: projectID, message: "hello",
            createdAt: tick, waitingForRunner: false, failure: failure,
            phase: phase, hostName: hostName)
    }

    // MARK: - Phase copy

    /// A card built the way `rehydratePendingHydrangea` builds one — no phase, no host — must read
    /// exactly as it did before slice 3: a chat sitting in the durable queue waiting for a host.
    @Test func aCardWithNoPhaseStillReadsAsQueued() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        let legacy = PendingHydrangeaDispatch(
            id: "pending-sentinel", projectID: ProjectID(rawValue: "p-sentinel"),
            message: "hello", createdAt: tick, waitingForRunner: true)
        #expect(legacy.phase == .waiting)
        #expect(legacy.hostName == nil)
        #expect(store.pendingHydrangeaStatus(legacy) == "Waiting for a host to free up…")
    }

    /// Each phase says a different thing, and the three that name a host name it. The fallbacks
    /// matter as much as the named forms: a phase is set the instant the ranking is known, and the
    /// ranking can name no host at all.
    @Test func eachPhaseHasItsOwnCopy() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let projectID = ProjectID(rawValue: "p-sentinel")

        #expect(
            store.pendingHydrangeaStatus(card(projectID, at: tick, phase: .capturing))
                == "Preparing this project to send…")
        #expect(
            store.pendingHydrangeaStatus(
                card(projectID, at: tick, phase: .materializing, hostName: "Studio"))
                == "Setting up this project on Studio…")
        #expect(
            store.pendingHydrangeaStatus(
                card(projectID, at: tick, phase: .cloning, hostName: "Studio"))
                == "Cloning this project on Studio…")
        #expect(
            store.pendingHydrangeaStatus(
                card(projectID, at: tick, phase: .starting, hostName: "Studio"))
                == "Starting your chat on Studio…")

        // Unnamed host: still the right verb, without inventing a machine.
        #expect(
            store.pendingHydrangeaStatus(card(projectID, at: tick, phase: .materializing))
                == "Setting up this project on the host…")
        #expect(
            store.pendingHydrangeaStatus(card(projectID, at: tick, phase: .cloning))
                == "Cloning this project on the host…")
        #expect(
            store.pendingHydrangeaStatus(card(projectID, at: tick, phase: .starting))
                == "Starting your chat…")

        // The four dispatch phases say four different things, and none of them says what a chat
        // merely sitting in the queue says — collapsing any pair would put the card back to
        // narrating one undifferentiated "working…".
        var copies = Set([
            HydrangeaDispatchPlaceholderPhase.capturing, .materializing, .cloning, .starting,
        ].map {
            store.pendingHydrangeaStatus(card(projectID, at: tick, phase: $0, hostName: "Studio"))
        })
        copies.insert(store.pendingHydrangeaStatus(PendingHydrangeaDispatch(
            id: "queued-sentinel", projectID: projectID, message: "hello", createdAt: tick,
            waitingForRunner: true)))
        #expect(copies.count == 5)
    }

    /// A failure is the one thing that outranks the phase: the card stops narrating progress and
    /// says what went wrong, rather than claiming a host is still setting the project up.
    @Test func aFailureOutranksThePhase() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)

        let failed = card(
            ProjectID(rawValue: "p-sentinel"), at: tick, phase: .materializing,
            hostName: "Studio", failure: "The host ran out of disk.")
        #expect(store.pendingHydrangeaStatus(failed) == "The host ran out of disk.")
    }

    // MARK: - The capture barrier

    /// The barrier's typed refusals collapse to exactly two §8 reasons that are *about the project*
    /// — enrollment and content policy — and one that is about the moment. Folding a busy repo or a
    /// missing branch into "not enrolled" would tell the user to enrol a project that already is.
    @Test func everyTypedRefusalKeepsItsMeaning() {
        #expect(
            AppStore.dispatchCaptureReason(HydrangeaProjectCaptureError.ineligible(.notAdmitted))
                == .unenrolledWithoutClone)
        #expect(
            AppStore.dispatchCaptureReason(
                HydrangeaProjectCaptureError.ineligible(.projectContentPolicyExcluded))
                == .projectContentPolicyExcluded)
        #expect(
            AppStore.dispatchCaptureReason(
                HydrangeaProjectCaptureError.ineligible(
                    .historyCaptureBudgetExceeded(
                        dimension: .expandedObjectBytes, limit: 1, observedAtLeast: 2)))
                == .captureBudgetExceeded)

        // Everything else is the same fact to the user: nothing durable to reproduce this from.
        for ineligibility: HydrangeaProjectCaptureError.Ineligibility in [
            .notGitWorktree, .bareRepository, .detachedHEAD, .operationInProgress("rebase"),
            .unmergedIndex, .ownerUnavailable,
            .projectKeyUnavailable, .fenceUnavailable, .defaultBranchMissing("main"),
        ] {
            #expect(
                AppStore.dispatchCaptureReason(
                    HydrangeaProjectCaptureError.ineligible(ineligibility))
                    == .noDurableProjectState)
        }
        for ineligibility: HydrangeaProjectCaptureError.Ineligibility in [
            .shallowRepository, .partialClone, .gitLFS,
        ] {
            #expect(
                AppStore.dispatchCaptureReason(
                    HydrangeaProjectCaptureError.ineligible(ineligibility))
                    == .unenrolledWithoutClone)
        }
        #expect(
            AppStore.dispatchCaptureReason(HydrangeaProjectCaptureError.captureBusy)
                == .noDurableProjectState)
        // An untyped error is not a capture refusal at all, and must not be read as one.
        struct Unrelated: Error {}
        #expect(AppStore.dispatchCaptureReason(Unrelated()) == .noDurableProjectState)
    }

    /// A project that cannot be captured at all — archived, ephemeral — clears its cached pin, so
    /// the composer stops previewing a materializer for a project that can no longer produce one.
    /// This is the preview's only invalidation: the cache is written by the barrier and by nothing
    /// else, and dispatch always re-captures, so a stale entry can never route a real chat.
    @Test func anUncapturableProjectClearsItsPreviewPin() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Invalidation sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.hydrangeaDispatchPinCache[project.id] = Self.pin()
        let archived = Project(
            id: project.id, name: project.name, rootPath: project.rootPath,
            defaultBranch: project.defaultBranch, createdAt: tick, archivedAt: tick)

        #expect(
            await store.captureProjectPinForDispatch(archived)
                == .unpinned(.unenrolledWithoutClone))
        #expect(store.hydrangeaDispatchPinCache[project.id] == nil)

        // Same answer for the ephemeral pseudo-project, which has no durable row to capture.
        let scratch = Project(
            id: AppStore.ephemeralProjectID, name: "Scratch", rootPath: repo.root,
            defaultBranch: project.defaultBranch, createdAt: tick)
        #expect(
            await store.captureProjectPinForDispatch(scratch)
                == .unpinned(.unenrolledWithoutClone))
    }

    /// With no producing Hydrangea runtime behind the durability port there is no pin and no way to
    /// get one — but the project is not disqualified, so the last pin survives. Losing it would
    /// silently downgrade the preview to a cloner on every send from a harness (or a cold boot)
    /// that has not brought the runtime up yet.
    @Test func aCaptureWithNoRuntimeLeavesTheLastPinInPlace() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Portless sentinel", rootPath: repo.root, defaultBranch: "main"))

        let pin = Self.pin()
        store.hydrangeaDispatchPinCache[project.id] = pin
        #expect(
            await store.captureProjectPinForDispatch(project)
                == .unpinned(.noDurableProjectState))
        #expect(store.hydrangeaDispatchPinCache[project.id] == pin)
    }

    /// End-to-end for the invalidation the preview depends on: a mesh that would materialize this
    /// project previews a materializer, and the barrier's refusal takes that promise back.
    @Test func aClearedPinTakesTheMaterializerPreviewWithIt() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Preview sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [PairedDevice(
            deviceID: "peer-sentinel", label: "Peer sentinel", staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .mac)]
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        let pin = Self.pin()
        store.hydrangeaDispatchPinCache[project.id] = pin
        store.runnerPresenceByHost["peer-sentinel"] = RunnerPresence(
            hostName: "Peer sentinel", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 4, backends: [], projects: [],
            canCreateProjects: true, updatedAt: tick, canMaterializeProjects: true,
            decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey(
                projectUUID: pin.projectUUID, generation: 1)])
        var peer = MeshReadinessFixture.readyPeer(
            "peer-sentinel", label: "Peer sentinel",
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true)
        peer.canMaterializeProjects = true
        store.setMeshPeersForTesting([peer])
        await store.projectionFoldPeers([peer])
        // `meshDispatchCandidates` gates on unified-projection readiness, which settles a beat after
        // the fold — pump until the host appears rather than racing it.
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            await store.projectionPublish()
            if store.projectionHostIsReady("peer-sentinel") { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try #require(store.projectionHostIsReady("peer-sentinel"))

        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Peer sentinel"))

        let archived = Project(
            id: project.id, name: project.name, rootPath: project.rootPath,
            defaultBranch: project.defaultBranch, createdAt: tick, archivedAt: tick)
        _ = await store.captureProjectPinForDispatch(archived)
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .noDurableProjectState))
    }

    /// The same end-to-end shape as ``aClearedPinTakesTheMaterializerPreviewWithIt``, for the other
    /// durable-fact refusal: an outgrown capture budget takes back a materializer preview exactly
    /// as a policy exclusion does, because both stay true however many hosts come online.
    @Test func aBudgetRefusalTakesTheMaterializerPreviewWithIt() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Budget sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [PairedDevice(
            deviceID: "peer-sentinel", label: "Peer sentinel", staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .mac)]
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: nil, defaultBranch: project.defaultBranch.value)
        let pin = Self.pin()
        store.hydrangeaDispatchPinCache[project.id] = pin
        store.runnerPresenceByHost["peer-sentinel"] = RunnerPresence(
            hostName: "Peer sentinel", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 4, backends: [], projects: [],
            canCreateProjects: true, updatedAt: tick, canMaterializeProjects: true,
            decryptableProjectKeyGenerations: [HydrangeaDecryptableProjectKey(
                projectUUID: pin.projectUUID, generation: 1)])
        var peer = MeshReadinessFixture.readyPeer(
            "peer-sentinel", label: "Peer sentinel",
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true)
        peer.canMaterializeProjects = true
        store.setMeshPeersForTesting([peer])
        await store.projectionFoldPeers([peer])
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            await store.projectionPublish()
            if store.projectionHostIsReady("peer-sentinel") { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try #require(store.projectionHostIsReady("peer-sentinel"))

        #expect(store.meshDispatchOutlook(for: project) == .materializer(hostName: "Peer sentinel"))

        // The barrier's outcome, folded into the cache exactly as `captureProjectPinForDispatch`
        // does for `.captureBudgetExceeded`: the pin goes, and the refusal is remembered because
        // there is no clone route to fall back to.
        store.hydrangeaDispatchPinCache[project.id] = nil
        store.hydrangeaDispatchProjectRefusal[project.id] = .captureBudgetExceeded
        #expect(
            store.meshDispatchOutlook(for: project)
                == .unavailable(reason: .captureBudgetExceeded))
    }

    /// The refusal only parks the send when there is no clone route: a project over its capture
    /// budget but still cloneable keeps previewing the fallback, not the refusal.
    @Test func aBudgetRefusalWithACloneRouteFallsBackToCloner() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Fallback sentinel", rootPath: repo.root, defaultBranch: "main"))

        store.syncHostID = "self-sentinel"
        store.pairedDevices = [PairedDevice(
            deviceID: "peer-sentinel", label: "Peer sentinel", staticPublicKey: Data(),
            pairedAt: tick, lastSeenAt: tick, kind: .mac)]
        store.projectDescriptorCache[project.id] = ProjectDescriptor(
            projectID: project.id, name: project.name, rootCommitSHA: "root-sentinel",
            normalizedRemote: "example.com/sentinel/repo",
            defaultBranch: project.defaultBranch.value,
            cloneURL: "https://example.com/sentinel/repo.git")
        store.hydrangeaDispatchPinCache[project.id] = nil
        store.hydrangeaDispatchProjectRefusal[project.id] = .captureBudgetExceeded
        store.runnerPresenceByHost["peer-sentinel"] = RunnerPresence(
            hostName: "Peer sentinel", kind: .mac, canRunAgents: true, acceptsMeshDispatch: true,
            activeSessionCount: 0, maxConcurrent: 4, backends: [], projects: [],
            canCreateProjects: true, updatedAt: tick, canMaterializeProjects: false,
            decryptableProjectKeyGenerations: [])
        let peer = MeshReadinessFixture.readyPeer(
            "peer-sentinel", label: "Peer sentinel",
            canReceiveSessionTransfer: true, canAcknowledgeDispatch: true)
        store.setMeshPeersForTesting([peer])
        await store.projectionFoldPeers([peer])
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            await store.projectionPublish()
            if store.projectionHostIsReady("peer-sentinel") { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        try #require(store.projectionHostIsReady("peer-sentinel"))

        #expect(
            store.meshDispatchOutlook(for: project)
                == .cloner(hostName: "Peer sentinel", hydrangeaBlocker: .captureBudgetExceeded))
    }

    // MARK: - Materialization progress

    private func progressEvent(_ projectID: ProjectID, _ fraction: Double) throws -> HydrangeaAppMessage {
        HydrangeaAppMessage(
            namespace: NucleicFacetNamespace.command,
            body: try NucleicAppEvent(
                event: .materializationProgress(projectID: projectID, fraction: fraction)).jsonValue())
    }

    /// The bar is the host's own number, and it only means something to a card that is waiting on
    /// that host's materialization: a late report for a card that has moved on or failed must not
    /// leave a value for the next dispatch of the same project to inherit.
    @Test func progressIsRecordedOnlyWhileAMaterializationIsPending() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let projectID = ProjectID(rawValue: "p-sentinel")

        // No card: ignored.
        await store.projectionReceiveAppEvent(try progressEvent(projectID, 0.4), from: "studio")
        #expect(store.hydrangeaMaterializationProgress.isEmpty)

        // A card in another phase: ignored, and the bar isn't offered.
        let capturing = card(projectID, at: tick, phase: .capturing)
        store.openPendingHydrangeaDispatch(capturing)
        await store.projectionReceiveAppEvent(try progressEvent(projectID, 0.4), from: "studio")
        #expect(store.hydrangeaMaterializationProgress.isEmpty)
        #expect(store.pendingHydrangeaProgress(capturing) == nil)

        // Materializing: recorded.
        let materializing = card(projectID, at: tick, phase: .materializing, hostName: "Studio")
        store.openPendingHydrangeaDispatch(materializing)
        #expect(store.pendingHydrangeaProgress(materializing) == nil)
        await store.projectionReceiveAppEvent(try progressEvent(projectID, 0.4), from: "studio")
        #expect(store.pendingHydrangeaProgress(materializing) == 0.4)

        // The progress stream is not retained where request replies are correlated.
        #expect(store.hydrangeaAppMessageInbox.bodies(
            from: "studio", namespace: NucleicFacetNamespace.command).isEmpty)
    }

    @Test func progressOnlyAdvancesAndStaysInRange() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let projectID = ProjectID(rawValue: "p-sentinel")
        let pending = card(projectID, at: tick, phase: .materializing, hostName: "Studio")
        store.openPendingHydrangeaDispatch(pending)

        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 0.6)
        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 0.3)
        #expect(store.pendingHydrangeaProgress(pending) == 0.6)

        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 7)
        #expect(store.pendingHydrangeaProgress(pending) == 1)

        // A hostile or corrupt value never reaches the view.
        let other = ProjectID(rawValue: "p-other")
        let otherCard = card(other, at: tick, phase: .materializing)
        store.openPendingHydrangeaDispatch(otherCard)
        store.recordHydrangeaMaterializationProgress(projectID: other, fraction: .nan)
        store.recordHydrangeaMaterializationProgress(projectID: other, fraction: -.infinity)
        #expect(store.pendingHydrangeaProgress(otherCard) == nil)
    }

    /// A card that fails, leaves the phase, or is dropped takes its number with it, and reopening
    /// starts from zero — a retry against another host must not show the last host's progress.
    @Test func progressDoesNotOutliveTheMaterialization() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let projectID = ProjectID(rawValue: "p-sentinel")
        let pending = card(projectID, at: tick, phase: .materializing, hostName: "Studio")

        store.openPendingHydrangeaDispatch(pending)
        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 0.5)
        #expect(store.pendingHydrangeaProgress(pending) == 0.5)

        store.failPendingHydrangea(recordID: pending.id, reason: "The host ran out of disk.")
        #expect(store.hydrangeaMaterializationProgress.isEmpty)
        var failed = pending
        failed.failure = "The host ran out of disk."
        #expect(store.pendingHydrangeaProgress(failed) == nil)

        store.openPendingHydrangeaDispatch(pending)
        #expect(store.hydrangeaMaterializationProgress[projectID] == nil)
        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 0.5)
        store.removePendingHydrangea(recordID: pending.id)
        #expect(store.hydrangeaMaterializationProgress.isEmpty)

        store.openPendingHydrangeaDispatch(pending)
        store.recordHydrangeaMaterializationProgress(projectID: projectID, fraction: 0.5)
        store.resolvePendingHydrangea(
            recordID: pending.id, landed: (hostID: "studio", sessionID: SessionID(rawValue: "s")))
        #expect(store.hydrangeaMaterializationProgress.isEmpty)
    }

    // MARK: - Card lifetime

    /// The card is opened *after* the two guards that can refuse the send outright, so a dispatch
    /// that never reaches the barrier never flashes a placeholder the user has to watch vanish.
    @Test func aRefusedSendNeverOpensACard() async throws {
        let repo = try await GitTestRepo()
        defer { repo.cleanup() }
        let tick = Date(timeIntervalSince1970: 1_704_067_200)
        let store = try makeStore(repo: repo, tick: tick)
        let project = try #require(
            await store.addProject(
                name: "Guard sentinel", rootPath: repo.root, defaultBranch: "main"))

        // No node is running in this harness, so the send is refused before the card.
        try #require(store.hydrangeaNode == nil)
        #expect(await store.dispatchChatToMesh(project: project, message: "hello") == nil)
        #expect(store.pendingHydrangeaDispatches.isEmpty)
        #expect(store.openPendingHydrangea == nil)
    }

    // MARK: - Fixtures

    private static func pin() -> HydrangeaMaterializationPin {
        let projectUUID = UUID(uuidString: "6C3F3B2A-0000-4000-8000-00000000A1B2")!
        func head(_ stream: HydrangeaStreamKind) -> HydrangeaPinnedHead {
            HydrangeaPinnedHead(
                projectUUID: projectUUID, stream: stream, writerDeviceID: "self-sentinel",
                manifestID: "manifest-\(stream.rawValue)", ownerGeneration: 1, snapshotSeq: 7,
                keyGeneration: 1)
        }
        return HydrangeaMaterializationPin(
            sourceDeviceID: "self-sentinel", projectUUID: projectUUID,
            history: head(.history), rootCheckout: head(.worktreeSnapshot),
            branches: [HydrangeaPinnedBranch(ref: "refs/heads/main", tipSHA: "tip-sentinel")],
            headBranch: "main", headTipSHA: "tip-sentinel")
    }
}
