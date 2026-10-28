import Foundation
import Testing
import HydrangeaProtocol
import HydrangeaCore
import HydrangeaMesh

@testable import HydrangeaNode
@testable import NucleicCore

/// A cockpit Mac advertises the `(project, generation)` pairs a real custody read opens, taking its
/// candidates from the durable heads. The heads are now reduced to those candidates inside the shard
/// store (`HydrangeaShardStore.projectLaneKeySlots()`) instead of being copied and sorted on the
/// main actor for every presence build; this pins that the card says exactly what it did before.
@MainActor
@Suite(
    "Presence card project keys", .serialized, .isolatedContainerSettings,
    .serializedHydrangeaNodeOverride)
struct PresenceCardProjectKeysTests {
    private func writeHeads(_ heads: [HydrangeaHead], project: UUID, root: URL) throws {
        let dir = root.appendingPathComponent(project.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(heads).write(to: dir.appendingPathComponent("heads.json"))
    }

    private func head(
        _ project: UUID, _ stream: HydrangeaStreamKind, session: String? = nil,
        keyGeneration: UInt64? = nil
    ) -> HydrangeaHead {
        HydrangeaHead(
            key: .init(projectUUID: project, stream: stream, sessionID: session),
            manifestID: "m-\(project.uuidString)-\(stream.rawValue)-\(session ?? "-")",
            ownerGeneration: 1, snapshotSeq: 1,
            ownerDeviceID: session == nil ? "mac-presence" : nil,
            keyGeneration: keyGeneration)
    }

    @Test("Only project-lane heads whose key custody opens are advertised")
    func cardAdvertisesOnlyOpenableProjectLaneSlots() async throws {
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        let root = URL(fileURLWithPath: fixture.repo.container, isDirectory: true)
            .appendingPathComponent("presence-custody", isDirectory: true)
        let service = HydrangeaService.unsafeUnlatchedForTesting(
            root: root, ownerDeviceID: { "mac-presence" })
        var factory = HydrangeaDurabilityRuntimeFactory { _, _, _ in service }
        factory.projectMutationFence = await node.projectMutationFence
        let owner = HydrangeaOwnerDeviceIDProvider()
        owner.install("mac-presence")
        try await node.durabilityRuntimeBox.installIfNeeded(
            factory: factory, root: root, escrow: .none, ownerDeviceID: owner)
        fixture.store.syncRunning = true
        fixture.store.hydrangeaDurabilityDiagnostics = HydrangeaDurabilityDiagnostics(
            state: .running, producerGenerationID: 1)
        #expect(fixture.store.runnerCredentialVault == nil)
        #expect(fixture.store.canMaterializeProjectsHere)

        // `held` has a generation-1 key and a project-lane history head: advertised.
        // `session` has a key but only a session-scoped head: not a candidate, so not advertised.
        // `keyless` has a project-lane head and no key: custody refuses it.
        // `rotated` has a generation-2 worktree-snapshot head but only a generation-1 key.
        let held = UUID(), session = UUID(), keyless = UUID(), rotated = UUID()
        for project in [held, session, rotated] { _ = try service.custody.ensureKey(for: project) }
        try writeHeads([head(held, .history)], project: held, root: root)
        try writeHeads(
            [head(session, .history, session: "s-1"), head(session, .lock)],
            project: session, root: root)
        try writeHeads([head(keyless, .history)], project: keyless, root: root)
        try writeHeads(
            [head(rotated, .worktreeSnapshot, keyGeneration: 2)], project: rotated, root: root)

        let card = try #require(await fixture.store.localRunnerPresence())
        #expect(card.decryptableProjectKeyGenerations == [
            HydrangeaDecryptableProjectKey(projectUUID: held, generation: 1),
        ])
        // The card agrees with the heads-derived candidates it used to be built from.
        let legacy = await service.headsSnapshot(projectUUID: nil).filter {
            $0.key.sessionID == nil
                && ($0.key.stream == .history || $0.key.stream == .worktreeSnapshot)
        }
        #expect(Set(legacy.map(\.key.projectUUID)) == [held, keyless, rotated])
    }
}
