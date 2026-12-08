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

    // MARK: - Card lifetime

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
