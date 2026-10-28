import Foundation
import Testing

@testable import HydrangeaCore
import HydrangeaProtocol

/// The cockpit's presence card needs one thing from the heads: which `(project, key generation)`
/// pairs the project-scoped content lanes need. `projectLaneKeySlots()` answers it inside the
/// store; these pin that it is exactly what the old "filter `headsSnapshot(nil)`" derivation
/// produced, and that the canonical order of `headsSnapshot` is unchanged by the cheaper sort.
@Suite("Hydrangea project-lane key slots", .serialized)
struct HydrangeaProjectLaneKeySlotsTests {
    private let projectA = UUID(uuidString: "0AC0FFEE-1234-4567-89AB-CDEF01234567")!
    private let projectB = UUID(uuidString: "C39CBE98-2F8B-45F6-A1FA-78E2F0B5B0BF")!
    private let projectC = UUID(uuidString: "FFFFFFFF-0000-4000-8000-000000000001")!
    private let projectD = UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!

    private func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-lane-slots-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func writeHeads(_ heads: [HydrangeaHead], project: UUID, root: URL) throws {
        let dir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(heads).write(to: dir.appendingPathComponent("heads.json"))
    }

    private func head(
        _ project: UUID, _ stream: HydrangeaStreamKind, session: String? = nil,
        owner: String? = "host-A", generation: UInt64 = 1, seq: UInt64 = 1,
        keyGeneration: UInt64? = nil, manifest: String? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: .init(projectUUID: project, stream: stream, sessionID: session),
            manifestID: manifest ?? "m-\(stream.rawValue)-\(session ?? "-")-\(owner ?? "-")",
            ownerGeneration: generation, snapshotSeq: seq,
            ownerDeviceID: owner, keyGeneration: keyGeneration)
    }

    /// A mixed bag: project-lane heads at several generations and writers, and every kind of head
    /// that must NOT contribute (session-scoped, lock, other stream kinds).
    private func mixedHeads(for project: UUID, lane: UInt64?) -> [HydrangeaHead] {
        var heads = [
            head(project, .history, owner: "host-A", keyGeneration: lane),
            head(project, .history, owner: "host-B"),
            head(project, .worktreeSnapshot, owner: "host-A", keyGeneration: 2),
            head(project, .history, session: "s-1", owner: nil, keyGeneration: 9),
            head(project, .worktreeSnapshot, session: "s-1", owner: nil, keyGeneration: 9),
            head(project, .lock, owner: nil, keyGeneration: 7),
        ]
        for stream in HydrangeaStreamKind.allCases
        where stream != .history && stream != .worktreeSnapshot && stream != .lock {
            heads.append(head(project, stream, session: "s-2", owner: nil, keyGeneration: 5))
        }
        return heads
    }

    /// The derivation `localRunnerPresence` used before the store answered it.
    @MainActor
    private func legacySlots(_ service: HydrangeaService) async -> Set<HydrangeaDecryptableProjectKey> {
        var slots: Set<HydrangeaDecryptableProjectKey> = []
        for head in await service.headsSnapshot(projectUUID: nil) {
            guard head.key.sessionID == nil,
                  head.key.stream == .history || head.key.stream == .worktreeSnapshot
            else { continue }
            slots.insert(HydrangeaDecryptableProjectKey(
                projectUUID: head.key.projectUUID,
                generation: head.keyGeneration.map { max($0, 1) } ?? 1))
        }
        return slots
    }

    @MainActor
    private func makeService(_ root: URL) -> HydrangeaService {
        HydrangeaService.unsafeUnlatchedForTesting(root: root, ownerDeviceID: { "host-A" })
    }

    @MainActor
    @Test func matchesTheHeadsSnapshotDerivationAndSkipsEverythingElse() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeHeads(mixedHeads(for: projectA, lane: nil), project: projectA, root: root)
        try writeHeads(mixedHeads(for: projectB, lane: 3), project: projectB, root: root)
        let service = makeService(root)

        let slots = await service.projectLaneKeySlots()

        #expect(slots == (await legacySlots(service)))
        // An absent generation reads as 1 (the store refuses a stored 0); session, lock and the
        // other stream kinds add nothing.
        #expect(slots == [
            .init(projectUUID: projectA, generation: 1),
            .init(projectUUID: projectA, generation: 2),
            .init(projectUUID: projectB, generation: 1),
            .init(projectUUID: projectB, generation: 2),
            .init(projectUUID: projectB, generation: 3),
        ])
    }

    @MainActor
    @Test func aProjectWithOnlySessionAndLockHeadsContributesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeHeads([
            head(projectA, .history, session: "s-1", owner: nil, keyGeneration: 4),
            head(projectA, .lock, owner: nil),
        ], project: projectA, root: root)
        let service = makeService(root)

        #expect(await service.projectLaneKeySlots().isEmpty)
        #expect(await service.projectLaneKeySlots() == (await legacySlots(service)))
    }

    @MainActor
    @Test func followsHeadChangesWithoutAStaleAnswer() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = makeService(root)
        #expect(await service.projectLaneKeySlots().isEmpty)

        try writeHeads([head(projectA, .history, keyGeneration: 1)], project: projectA, root: root)
        // A second project appearing later is enumerated too; nothing is memoized across calls.
        try writeHeads([head(projectB, .worktreeSnapshot, keyGeneration: 6)], project: projectB, root: root)
        let slots = await service.projectLaneKeySlots()
        #expect(slots == [
            .init(projectUUID: projectA, generation: 1),
            .init(projectUUID: projectB, generation: 6),
        ])
        #expect(slots == (await legacySlots(service)))
    }

    @MainActor
    @Test func aProjectUnderPendingEvictionContributesNothing() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeHeads([head(projectA, .history, keyGeneration: 2)], project: projectA, root: root)
        try writeHeads([head(projectB, .history, keyGeneration: 3)], project: projectB, root: root)
        let service = makeService(root)
        #expect(await service.projectLaneKeySlots().count == 2)

        let digest = try await service.store.headsDigest(project: projectA)
        guard case .prepared = await service.store.prepareEviction(
            project: projectA, expectedHeadsDigest: digest)
        else {
            Issue.record("eviction was not prepared")
            return
        }

        // `writerHeads` serves none while heads are retracted, and so must this.
        #expect(await service.projectLaneKeySlots() == [
            .init(projectUUID: projectB, generation: 3),
        ])
        #expect(await service.projectLaneKeySlots() == (await legacySlots(service)))
    }

    @MainActor
    @Test func headsSnapshotKeepsItsCanonicalOrder() async throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // UUIDs whose uppercase strings span digit-first, letter-first and all-F prefixes, with
        // several sessions, writers and manifests per project so every comparator branch is hit.
        for project in [projectA, projectB, projectC, projectD] {
            var heads = mixedHeads(for: project, lane: 2)
            heads.append(head(project, .history, owner: "host-C", manifest: "zz"))
            heads.append(head(project, .history, session: "s-0", owner: nil, manifest: "a"))
            heads.append(head(project, .history, session: "s-3", owner: nil, manifest: "b"))
            try writeHeads(heads, project: project, root: root)
        }
        let service = makeService(root)

        let snapshot = await service.headsSnapshot(projectUUID: nil)

        // The reference is the pre-change comparator, spelled with `uuidString` on every compare.
        func reference(_ project: UUID) async -> [HydrangeaHead] {
            await service.store.writerHeads(projectUUID: project).sorted { lhs, rhs in
                let left = lhs.key
                let right = rhs.key
                if left.streamKey.projectUUID != right.streamKey.projectUUID {
                    return left.streamKey.projectUUID.uuidString
                        < right.streamKey.projectUUID.uuidString
                }
                if left.streamKey.stream != right.streamKey.stream {
                    return left.streamKey.stream.rawValue < right.streamKey.stream.rawValue
                }
                if left.streamKey.sessionID != right.streamKey.sessionID {
                    guard let leftSession = left.streamKey.sessionID else { return true }
                    guard let rightSession = right.streamKey.sessionID else { return false }
                    return leftSession < rightSession
                }
                if left.writerDeviceID != right.writerDeviceID {
                    guard let leftWriter = left.writerDeviceID else { return true }
                    guard let rightWriter = right.writerDeviceID else { return false }
                    return leftWriter < rightWriter
                }
                return lhs.value.manifestID < rhs.value.manifestID
            }.map(\.value)
        }
        var expected: [HydrangeaHead] = []
        for project in [projectA, projectB, projectC, projectD].sorted(by: {
            $0.uuidString < $1.uuidString
        }) {
            expected.append(contentsOf: await reference(project))
        }
        #expect(!expected.isEmpty)
        #expect(snapshot == expected)

        // And a single-project request is that project's slice of the same order.
        #expect(await service.headsSnapshot(projectUUID: projectB) == (await reference(projectB)))
    }
}
