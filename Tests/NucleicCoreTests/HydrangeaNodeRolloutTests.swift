import Foundation
import Testing

@testable import NucleicCore

@MainActor
@Suite("HydrangeaNode rollout", .serialized, .isolatedContainerSettings)
struct HydrangeaNodeRolloutTests {
    @Test func resolverPrecedenceIsEnvironmentThenDefaultsThenServer() {
        let defaults = EphemeralDefaults()
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == .server)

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

    @Test("Unavailable ownership checkpoints clamp to client", arguments: [
        HydrangeaNodeRollout.replicationProducer,
    ])
    func unavailableCheckpointClampsToClient(_ checkpoint: HydrangeaNodeRollout) {
        let defaults = EphemeralDefaults()
        defaults.set(checkpoint.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)
        #expect(HydrangeaNodeRollout.resolve(environment: [:], defaults: defaults) == .client)
        #expect(HydrangeaNodeRollout.resolve(
            environment: [HydrangeaNodeRollout.environmentKey: checkpoint.rawValue],
            defaults: EphemeralDefaults()) == .client)
    }

    /// The in-process test override takes precedence over environment/defaults, but it is not a
    /// way around the compiled ceiling: it goes through the same clamp, so a test cannot select
    /// a checkpoint the binary does not implement.
    @Test("The task-local override is clamped by the same compiled ceiling")
    func taskLocalOverrideClampsIdentically() {
        let defaults = EphemeralDefaults()
        defaults.set(
            HydrangeaNodeRollout.legacy.rawValue, forKey: HydrangeaNodeRollout.defaultsKey)

        // Compiled checkpoints pass through, and beat the persisted default.
        for checkpoint in [HydrangeaNodeRollout.legacy, .server, .client] {
            #expect(HydrangeaNodeRollout.resolve(
                override: checkpoint, environment: [:], defaults: defaults) == checkpoint)
        }

        // The uncompiled one clamps to the same ceiling the other paths use.
        #expect(HydrangeaNodeRollout.resolve(
            override: .replicationProducer, environment: [:], defaults: defaults) == .client)
        #expect(HydrangeaNodeRollout.resolve(
            override: .replicationProducer,
            environment: [HydrangeaNodeRollout.environmentKey: "server"],
            defaults: defaults) == .client)

        // No override falls back to the environment/defaults chain unchanged.
        #expect(HydrangeaNodeRollout.resolve(
            override: nil, environment: [:], defaults: defaults) == .legacy)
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
