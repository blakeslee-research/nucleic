import Foundation
import Testing
import HydrangeaProtocol
@testable import HydrangeaCore

@Suite("Hydrangea eviction planner")
struct HydrangeaEvictionPlannerTests {
    private let projectUUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func lane(
        _ writer: String?, stream: HydrangeaStreamKind = .history
    ) -> HydrangeaStoredHeadKey {
        HydrangeaStoredHeadKey(
            streamKey: HydrangeaStreamKey(
                projectUUID: projectUUID, stream: stream, sessionID: nil),
            writerDeviceID: writer)
    }

    private func inventory(
        complete: Bool = true,
        open: Bool = false,
        lastActiveAt: Date? = Date(timeIntervalSince1970: 1_900_000_000),
        empty: Bool = false
    ) -> HydrangeaStorageInventorySnapshot {
        HydrangeaStorageInventorySnapshot(
            capturedAt: now,
            isComplete: complete,
            ownedProjectUUIDs: empty ? [] : [projectUUID],
            openProjectUUIDs: open ? [projectUUID] : [],
            sessions: empty ? [] : [.init(
                sessionID: "session",
                projectUUID: projectUUID,
                isOpen: open,
                lastActiveAt: lastActiveAt)])
    }

    private func ledger(unassignedAt: Date? = nil) -> HydrangeaHoldingLedgerState {
        .present(HydrangeaHoldingLedger(
            projectUUID: projectUUID,
            holdingReason: .unassigned,
            unassignedSince: unassignedAt
                ?? now.addingTimeInterval(-HydrangeaEvictionPlanner.graceInterval),
            updatedAt: now))
    }

    private func evaluate(
        decision: HydrangeaHoldDecision = .notAssigned,
        ledgerState: HydrangeaHoldingLedgerState? = nil,
        headsDigest: String? = "digest",
        headCount: Int = 1,
        /// Test-local shorthand for "one lane, this placement set". The planner itself no longer
        /// accepts an aggregate replica set — only `replicaSetsByLane` decides.
        replicaSet: Set<String>? = ["peer-a", "peer-b"],
        knownOwners: Set<String> = ["owner", "self"],
        connectedPeers: Set<String> = ["peer-a", "peer-b", "owner", "self"],
        inventory: HydrangeaStorageInventorySnapshot?? = nil,
        overCap: Bool = false,
        diskPressure: Bool = false,
        replicaSetsByLane: [HydrangeaStoredHeadKey: Set<String>]?? = nil
    ) -> HydrangeaEvictionVerdict {
        HydrangeaEvictionPlanner.evaluate(.init(
            projectUUID: projectUUID,
            decision: decision,
            ledgerState: ledgerState ?? ledger(),
            headsDigest: headsDigest,
            headCount: headCount,
            knownOwners: knownOwners,
            connectedPeers: connectedPeers,
            inventory: inventory ?? self.inventory(),
            overCap: overCap,
            diskPressure: diskPressure,
            selfDeviceID: "self",
            now: now,
            replicaSetsByLane: replicaSetsByLane
                ?? replicaSet.map { [lane("owner"): $0] }))
    }

    @Test("Open projects are protected")
    func protectedOpen() {
        #expect(evaluate(inventory: inventory(open: true)) == .keep(.protectedOpen))
    }

    @Test("Recent projects are protected")
    func protectedRecent() {
        #expect(evaluate(inventory: inventory(
            lastActiveAt: now.addingTimeInterval(-1))) == .keep(.protectedRecent))
    }

    @Test("Unknown session activity is protected")
    func protectedUnknownActivity() {
        #expect(evaluate(inventory: inventory(lastActiveAt: nil))
            == .keep(.protectedUnknownActivity))
    }

    @Test("Missing inventory keeps")
    func inventoryUnavailable() {
        #expect(evaluate(inventory: .some(nil)) == .keep(.inventoryUnavailable))
        #expect(evaluate(inventory: inventory(empty: true)) == .keep(.inventoryUnavailable))
    }

    @Test("Incomplete inventory keeps")
    func inventoryIncomplete() {
        #expect(evaluate(inventory: inventory(complete: false)) == .keep(.inventoryIncomplete))
    }

    @Test("Pinned decisions keep")
    func decisionPinned() {
        #expect(evaluate(decision: .pinned) == .keep(.decisionPinned))
    }

    @Test("Replica decisions keep")
    func decisionReplica() {
        #expect(evaluate(decision: .replica) == .keep(.decisionReplica))
    }

    @Test("Unknown decisions keep")
    func decisionUnknown() {
        #expect(evaluate(decision: .unknown) == .keep(.decisionUnknown))
    }

    @Test("Absent ledgers keep")
    func ledgerAbsent() {
        #expect(evaluate(ledgerState: .absent) == .keep(.ledgerAbsent))
        #expect(evaluate(ledgerState: .present(HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .unknown, updatedAt: now)))
            == .keep(.ledgerAbsent))
    }

    @Test("Unreadable ledgers keep")
    func ledgerUnreadable() {
        #expect(evaluate(ledgerState: .unreadable("bad")) == .keep(.ledgerUnreadable))
    }

    @Test("Unreadable heads keep")
    func headsUnreadable() {
        #expect(evaluate(headsDigest: nil) == .keep(.headsUnreadable))
    }

    @Test("Empty heads keep")
    func headsEmpty() {
        #expect(evaluate(headCount: 0) == .keep(.headsEmpty))
    }

    @Test("Unknown replica sets keep")
    func replicaSetUnknown() {
        #expect(evaluate(replicaSet: nil) == .keep(.replicaSetUnknown))
        #expect(evaluate(replicaSetsByLane: .some(nil)) == .keep(.replicaSetUnknown))
    }

    @Test("Empty replica sets keep")
    func replicaSetEmpty() {
        #expect(evaluate(replicaSet: []) == .keep(.replicaSetEmpty))
    }

    @Test("Unelapsed grace keeps")
    func graceNotElapsed() {
        #expect(evaluate(ledgerState: ledger(
            unassignedAt: now.addingTimeInterval(
                -HydrangeaEvictionPlanner.graceInterval + 1))) == .keep(.graceNotElapsed))
    }

    @Test("Owners require storage pressure")
    func ownerNotUnderPressure() {
        let ownerLedger = HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .owner, updatedAt: now)
        #expect(evaluate(
            decision: .owner, ledgerState: .present(ownerLedger))
            == .keep(.ownerNotUnderPressure))
    }

    @Test("Elapsed grace admits an unassigned project")
    func graceElapsed() {
        guard case .candidate(let lanes, let reason) = evaluate() else {
            Issue.record("expected candidate")
            return
        }
        #expect(lanes[lane("owner")]?.required == 2)
        #expect(reason == .graceElapsed)
    }

    @Test("Cap pressure skips grace but not the other gates")
    func capPressure() {
        guard case .candidate(_, let reason) = evaluate(
            ledgerState: ledger(unassignedAt: now), overCap: true)
        else {
            Issue.record("expected pressure candidate")
            return
        }
        #expect(reason == .capPressure)
        #expect(evaluate(
            ledgerState: .unreadable("bad"), overCap: true) == .keep(.ledgerUnreadable))
    }

    @Test("Owned but idle is a pressure candidate")
    func ownerIdleCandidate() {
        let ownerLedger = HydrangeaHoldingLedger(
            projectUUID: projectUUID, holdingReason: .owner, updatedAt: now)
        guard case .candidate(_, let reason) = evaluate(
            decision: .owner, ledgerState: .present(ownerLedger), diskPressure: true)
        else {
            Issue.record("expected owner candidate")
            return
        }
        #expect(reason == .capPressure)
    }

    @Test("Confirmation candidates exclude self and disconnected peers")
    func confirmationCandidates() {
        guard case .candidate(let lanes, _) = evaluate(
            replicaSet: ["peer-a", "offline"],
            knownOwners: ["self", "owner", "offline-owner"],
            connectedPeers: ["self", "peer-a", "owner"])
        else {
            Issue.record("expected candidate")
            return
        }
        #expect(lanes[lane("owner")]?.confirmationCandidates == ["peer-a", "owner"])
    }

    /// Placement assigned the project to this device. Whatever the folded hold decision says, a
    /// member of the project's own replica set never drops it.
    @Test("A replica set containing self is always a keep")
    func replicaSetContainingSelfIsKept() {
        #expect(evaluate(replicaSet: ["peer-a", "self"]) == .keep(.decisionReplica))
        #expect(evaluate(
            decision: .owner,
            ledgerState: .present(HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: .owner, updatedAt: now)),
            replicaSet: ["self"],
            overCap: true) == .keep(.decisionReplica))
    }

    @Test("Every live writer lane needs a complete nonempty replica set")
    func everyWriterLaneNeedsAReplicaSet() {
        let a = lane("writer-a")
        let b = lane("writer-b", stream: .worktreeSnapshot)
        #expect(evaluate(
            headCount: 2,
            replicaSetsByLane: [a: ["peer-a", "peer-b"]]) == .keep(.replicaSetUnknown))
        #expect(evaluate(
            headCount: 2,
            replicaSetsByLane: [a: ["peer-a", "peer-b"], b: []])
            == .keep(.replicaSetEmpty))
        #expect(evaluate(
            headCount: 1,
            replicaSetsByLane: [lane(nil): ["peer-a"]]) == .keep(.replicaSetUnknown))
    }

    @Test("Assignment in any writer lane protects the whole project")
    func assignmentInAnyWriterLaneKeeps() {
        #expect(evaluate(
            headCount: 2,
            replicaSetsByLane: [
                lane("writer-a"): ["peer-a", "peer-b"],
                lane("writer-b", stream: .worktreeSnapshot): ["peer-c", "self"],
            ]) == .keep(.decisionReplica))
    }

    /// The spec forbids folding lanes together before they are tested. The property that states is
    /// *independence*: changing one lane's placement set may change that lane's requirement and
    /// must change no other's. A union would have coupled them — widening writer-b would raise
    /// writer-a's bar and hand writer-a peers that hold nothing of its lane.
    @Test("Each lane's requirement depends only on that lane's own placements")
    func laneRequirementsAreIndependentPerLane() {
        let a = lane("writer-a")
        let b = lane("writer-b", stream: .worktreeSnapshot)
        func requirements(
            forWriterB bSet: Set<String>
        ) -> [HydrangeaStoredHeadKey: HydrangeaEvictionLaneRequirement] {
            guard case .candidate(let lanes, _) = evaluate(
                headCount: 2,
                knownOwners: [],
                connectedPeers: ["peer-a", "peer-b", "peer-c", "peer-d"],
                replicaSetsByLane: [a: ["peer-a"], b: bSet])
            else {
                Issue.record("expected candidate")
                return [:]
            }
            return lanes
        }
        let narrow = requirements(forWriterB: ["peer-b"])
        let wide = requirements(forWriterB: ["peer-b", "peer-c", "peer-d"])
        #expect(narrow[a] == wide[a])
        #expect(narrow[a]?.required == 1)
        #expect(narrow[a]?.confirmationCandidates == ["peer-a"])
        #expect(narrow[b]?.required == 1)
        #expect(wide[b]?.required == 2)
        #expect(wide[b]?.confirmationCandidates == ["peer-b", "peer-c", "peer-d"])
        #expect(Set(wide.keys) == [a, b])
    }

    /// The cross-lane union survives only as a log label. Assert it never decides: a lane placed
    /// nowhere keeps the project even when the union across lanes is well populated.
    @Test("The cross-lane superset is diagnostic and never decides")
    func laneSupersetIsDiagnosticOnly() {
        let candidate = HydrangeaEvictionPlanner.Candidate(
            projectUUID: projectUUID,
            decision: .notAssigned,
            ledgerState: ledger(),
            headsDigest: "digest",
            headCount: 2,
            knownOwners: ["owner", "self"],
            connectedPeers: ["peer-a", "peer-b", "owner", "self"],
            inventory: inventory(),
            overCap: false,
            selfDeviceID: "self",
            now: now,
            replicaSetsByLane: [
                lane("writer-a"): ["peer-a", "peer-b"],
                lane("writer-b", stream: .worktreeSnapshot): [],
            ])
        #expect(candidate.laneReplicaSetSupersetForDiagnostics == ["peer-a", "peer-b"])
        #expect(HydrangeaEvictionPlanner.evaluate(candidate) == .keep(.replicaSetEmpty))
    }

    /// A project the user deleted locally is absent from a complete inventory even though this
    /// device is a verified owner: only then is an `.owner` decision downgraded.
    @Test("Only an owner decision is downgraded for a relinquished project")
    func relinquishedProjectDowngradesOnlyOwner() {
        let complete = inventory(empty: true)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .owner, projectUUID: projectUUID, inventory: complete,
            knownOwners: ["self"], selfDeviceID: "self") == .notAssigned)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .replica, projectUUID: projectUUID, inventory: complete,
            knownOwners: ["self"], selfDeviceID: "self") == .replica)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .pinned, projectUUID: projectUUID, inventory: complete,
            knownOwners: ["self"], selfDeviceID: "self") == .pinned)
        // Not a verified owner, still present in the inventory, or an incomplete inventory: no
        // downgrade, because none of those prove the user deleted the project here.
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .owner, projectUUID: projectUUID, inventory: complete,
            knownOwners: ["peer-a"], selfDeviceID: "self") == .owner)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .owner, projectUUID: projectUUID, inventory: inventory(),
            knownOwners: ["self"], selfDeviceID: "self") == .owner)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .owner, projectUUID: projectUUID,
            inventory: inventory(complete: false, empty: true),
            knownOwners: ["self"], selfDeviceID: "self") == .owner)
        #expect(HydrangeaEvictionPlanner.decisionForRelinquishedProject(
            .owner, projectUUID: projectUUID, inventory: nil,
            knownOwners: ["self"], selfDeviceID: "self") == .owner)
    }

    // MARK: - Materialized tenancy (§7.2)

    /// Tenancy is consulted the moment the inventory is known complete — ahead of activity, the
    /// hold decision, the ledger, the heads, replica cover, the grace clock, and both pressure
    /// triggers. Every input below is deliberately set to whatever *would* decide the project's
    /// fate at its own gate; a tenanted project must never reach any of them.
    @Test("A tenanted project is refused before age, pressure, and replica cover")
    func tenancyIsCheckedBeforeEveryOtherGate() {
        func tenanted(
            open: Bool = false,
            lastActiveAt: Date? = Date(timeIntervalSince1970: 1_900_000_000)
        ) -> HydrangeaStorageInventorySnapshot {
            HydrangeaStorageInventorySnapshot(
                capturedAt: now,
                isComplete: true,
                ownedProjectUUIDs: [projectUUID],
                openProjectUUIDs: open ? [projectUUID] : [],
                sessions: [.init(
                    sessionID: "session", projectUUID: projectUUID,
                    isOpen: open, lastActiveAt: lastActiveAt)],
                tenantedProjectUUIDs: [projectUUID])
        }

        // The exact inputs that produce a candidate without tenancy.
        #expect(evaluate() != .keep(.tenanted))
        #expect(evaluate(inventory: tenanted()) == .keep(.tenanted))

        // Past the grace clock, over cap, and under disk pressure at once: still refused.
        #expect(evaluate(
            ledgerState: ledger(unassignedAt: now.addingTimeInterval(-10 * 365 * 86_400)),
            inventory: tenanted(),
            overCap: true,
            diskPressure: true) == .keep(.tenanted))

        // Fully covered elsewhere, in every lane, by connected peers that are not this device.
        #expect(evaluate(
            headCount: 2,
            inventory: tenanted(),
            replicaSetsByLane: [
                lane("writer-a"): ["peer-a", "peer-b"],
                lane("writer-b", stream: .worktreeSnapshot): ["peer-a", "peer-b"],
            ]) == .keep(.tenanted))

        // The project is also relinquished-looking, owner-decided, and pressured — the path that
        // downgrades `.owner` to `.notAssigned` and starts collecting. Tenancy still wins.
        #expect(evaluate(
            decision: .owner,
            ledgerState: .present(HydrangeaHoldingLedger(
                projectUUID: projectUUID, holdingReason: .materialized, updatedAt: now)),
            inventory: tenanted(),
            diskPressure: true) == .keep(.tenanted))

        // It outranks the *keep* gates below it too, so the reported reason names the real cause.
        #expect(evaluate(inventory: tenanted(open: true)) == .keep(.tenanted))
        #expect(evaluate(inventory: tenanted(lastActiveAt: nil)) == .keep(.tenanted))
        #expect(evaluate(
            ledgerState: .unreadable("bad"), inventory: tenanted()) == .keep(.tenanted))
        #expect(evaluate(headsDigest: nil, inventory: tenanted()) == .keep(.tenanted))
        #expect(evaluate(replicaSet: nil, inventory: tenanted()) == .keep(.tenanted))
    }

    /// The two fail-closed inventory guards stay ahead of tenancy: an inventory that could not be
    /// read or completed proves nothing either way, and its empty tenancy set must not be mistaken
    /// for "nothing is tenanted here".
    @Test("Inventory completeness is still decided before tenancy")
    func tenancyDoesNotOutrankTheCompletenessGuards() {
        let incomplete = HydrangeaStorageInventorySnapshot(
            capturedAt: now, isComplete: false,
            ownedProjectUUIDs: [projectUUID], openProjectUUIDs: [], sessions: [],
            tenantedProjectUUIDs: [projectUUID])
        #expect(evaluate(inventory: incomplete) == .keep(.inventoryIncomplete))
        #expect(evaluate(inventory: .some(nil)) == .keep(.inventoryUnavailable))

        // A complete inventory that simply does not name this project is not tenancy.
        let other = HydrangeaStorageInventorySnapshot(
            capturedAt: now, isComplete: true,
            ownedProjectUUIDs: [projectUUID], openProjectUUIDs: [],
            sessions: [.init(
                sessionID: "session", projectUUID: projectUUID, isOpen: false,
                lastActiveAt: Date(timeIntervalSince1970: 1_900_000_000))],
            tenantedProjectUUIDs: [UUID()])
        guard case .candidate = evaluate(inventory: other) else {
            Issue.record("a foreign tenancy should not protect this project")
            return
        }
    }

    /// Disk pressure is a candidate trigger in its own right, independent of the byte cap.
    @Test("Disk pressure alone skips the grace clock")
    func diskPressureSkipsGrace() {
        guard case .candidate(_, let reason) = evaluate(
            ledgerState: ledger(unassignedAt: now), diskPressure: true)
        else {
            Issue.record("expected pressure candidate")
            return
        }
        #expect(reason == .capPressure)
        #expect(evaluate(ledgerState: ledger(unassignedAt: now)) == .keep(.graceNotElapsed))
    }

    @MainActor
    @Test("A post-journal prepare failure is recovered without losing the project")
    func postJournalPrepareFailureRecoversHeads() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-post-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = UUID()
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        let key = try service.custody.ensureKey(for: project)
        let manifest = HydrangeaManifest(
            project: .init(uuid: project), stream: .history, ownerDeviceID: "self",
            ownerGeneration: 1, snapshotSeq: 1, payloadKind: .gitPack, shards: [],
            createdAtMs: 1)
        let sealed = try manifest.sealed(with: HydrangeaCrypto(projectKey: key))
        try await service.store.putManifest(
            ciphertext: sealed.ciphertext, expectedID: sealed.id, projectUUID: project)
        try await service.store.advanceHead(manifest.head(manifestID: sealed.id))
        try await service.store.writeHoldingLedger(HydrangeaHoldingLedger(
            projectUUID: project, holdingReason: .owner, updatedAt: now))

        let failingStore = HydrangeaShardStore(
            root: root,
            keyProvider: { _ in nil },
            writeHeads: { data, url in
                if url.lastPathComponent == "heads.json" {
                    throw InjectedPostJournalWriteError()
                }
                try data.write(to: url, options: .atomic)
            })
        let digest = try await failingStore.headsDigest(project: project)
        guard case .unreadable = await failingStore.prepareEviction(
            project: project, expectedHeadsDigest: digest)
        else {
            Issue.record("expected the injected post-journal write failure")
            return
        }

        let replacement = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "self" })
        #expect(await replacement.recoverPendingEvictions() == [project])
        #expect(try await replacement.store.strictHeads(projectUUID: project).isEmpty == false)
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(project.uuidString).path,
            isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
    }
}

private struct InjectedPostJournalWriteError: Error {}
