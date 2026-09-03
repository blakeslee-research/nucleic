import Foundation
import Testing
@testable import HydrangeaCore

@Suite("Hydrangea eviction planner")
struct HydrangeaEvictionPlannerTests {
    private let projectUUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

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
        replicaSet: Set<String>? = ["peer-a", "peer-b"],
        knownOwners: Set<String> = ["owner", "self"],
        connectedPeers: Set<String> = ["peer-a", "peer-b", "owner", "self"],
        inventory: HydrangeaStorageInventorySnapshot?? = nil,
        overCap: Bool = false,
        diskPressure: Bool = false
    ) -> HydrangeaEvictionVerdict {
        HydrangeaEvictionPlanner.evaluate(.init(
            projectUUID: projectUUID,
            decision: decision,
            ledgerState: ledgerState ?? ledger(),
            headsDigest: headsDigest,
            headCount: headCount,
            replicaSet: replicaSet,
            knownOwners: knownOwners,
            connectedPeers: connectedPeers,
            inventory: inventory ?? self.inventory(),
            overCap: overCap,
            diskPressure: diskPressure,
            selfDeviceID: "self",
            now: now))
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
        guard case .candidate(let required, _, let reason) = evaluate() else {
            Issue.record("expected candidate")
            return
        }
        #expect(required == 2)
        #expect(reason == .graceElapsed)
    }

    @Test("Cap pressure skips grace but not the other gates")
    func capPressure() {
        guard case .candidate(_, _, let reason) = evaluate(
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
        guard case .candidate(_, _, let reason) = evaluate(
            decision: .owner, ledgerState: .present(ownerLedger), diskPressure: true)
        else {
            Issue.record("expected owner candidate")
            return
        }
        #expect(reason == .capPressure)
    }

    @Test("Confirmation candidates exclude self and disconnected peers")
    func confirmationCandidates() {
        guard case .candidate(_, let candidates, _) = evaluate(
            replicaSet: ["peer-a", "offline"],
            knownOwners: ["self", "owner", "offline-owner"],
            connectedPeers: ["self", "peer-a", "owner"])
        else {
            Issue.record("expected candidate")
            return
        }
        #expect(candidates == ["peer-a", "owner"])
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

    /// Disk pressure is a candidate trigger in its own right, independent of the byte cap.
    @Test("Disk pressure alone skips the grace clock")
    func diskPressureSkipsGrace() {
        guard case .candidate(_, _, let reason) = evaluate(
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
        let service = HydrangeaService(root: root, ownerDeviceID: { "self" })
        let key = service.custody.ensureKey(for: project)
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

        let replacement = HydrangeaService(root: root, ownerDeviceID: { "self" })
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
