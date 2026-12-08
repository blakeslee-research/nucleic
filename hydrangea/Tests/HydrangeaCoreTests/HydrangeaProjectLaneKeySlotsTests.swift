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

}
