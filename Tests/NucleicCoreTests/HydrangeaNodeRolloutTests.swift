import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite("HydrangeaNode rollout", .serialized, .isolatedContainerSettings)
struct HydrangeaNodeRolloutTests {
    @Test func resolverPrecedenceIsEnvironmentThenDefaultsThenLegacy() {
        let defaults = EphemeralDefaults()
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == .legacy)

        defaults.set(HydrangeaNodeRollout.server.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == .server)

        let environment = [
            HydrangeaNodeRollout.environmentKey: HydrangeaNodeRollout.legacy.rawValue
        ]
        #expect(HydrangeaNodeRollout.resolve(
            environment: environment,
            defaults: defaults) == .legacy)
    }

    @Test func invalidEnvironmentFailsClosedInsteadOfFallingThrough() {
        let defaults = EphemeralDefaults()
        defaults.set(HydrangeaNodeRollout.server.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)

        #expect(HydrangeaNodeRollout.resolve(
            environment: [HydrangeaNodeRollout.environmentKey: "future-checkpoint"],
            defaults: defaults) == .legacy)
    }

    @Test("Unavailable ownership checkpoints clamp to server", arguments: [
        HydrangeaNodeRollout.client,
        HydrangeaNodeRollout.replicationProducer,
    ])
    func unavailableCheckpointClampsToServer(_ checkpoint: HydrangeaNodeRollout) {
        let defaults = EphemeralDefaults()
        defaults.set(checkpoint.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == .server)
        #expect(HydrangeaNodeRollout.resolve(
            environment: [HydrangeaNodeRollout.environmentKey: checkpoint.rawValue],
            defaults: EphemeralDefaults()) == .server)
    }

    @Test func appStoreSnapshotsSelectionAtLaunch() async throws {
        let defaults = EphemeralDefaults()
        defaults.set(
            HydrangeaNodeRollout.server.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)
        let launchRollout = HydrangeaNodeRollout.resolve(
            environment: [:], defaults: defaults)

        let fixture = try await AppStoreHydrangeaFixture(rollout: launchRollout)
        defer { fixture.cleanup() }
        #expect(fixture.store.hydrangeaNodeRollout == .server)

        defaults.set(
            HydrangeaNodeRollout.legacy.rawValue,
            forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(
            environment: [:], defaults: defaults) == .legacy)
        #expect(fixture.store.hydrangeaNodeRollout == .server)
    }
}
