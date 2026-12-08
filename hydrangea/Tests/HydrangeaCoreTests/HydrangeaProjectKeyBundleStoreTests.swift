import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@testable import HydrangeaCore
import HydrangeaProtocol

@Suite("Hydrangea project key bundle store", .serialized)
struct HydrangeaProjectKeyBundleStoreTests {
    private let projectA = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
    private let projectB = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!

    private final class LockedPaths: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [String] = []

        func append(_ path: String) {
            lock.lock()
            storage.append(path)
            lock.unlock()
        }

        var values: [String] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hydrangea-project-key-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func project(
        _ uuid: UUID,
        _ generations: [(UInt64, UInt8)],
        active: UInt64,
        revisedAt: TimeInterval,
        revokedThrough: UInt64? = nil
    ) -> HydrangeaProjectKeyBundle.Project {
        HydrangeaProjectKeyBundle.Project(
            projectUUID: uuid,
            generations: generations.map {
                .init(generation: $0.0, keyBytes: Data(repeating: $0.1, count: 32))
            },
            activeGeneration: active,
            revisedAt: Date(timeIntervalSinceReferenceDate: revisedAt),
            revokedThroughGeneration: revokedThrough,
            revokedAt: revokedThrough.map { _ in
                Date(timeIntervalSinceReferenceDate: revisedAt)
            })
    }

    private func bundle(
        producer: String,
        revision: UInt64,
        revisedAt: TimeInterval,
        projects: [HydrangeaProjectKeyBundle.Project]
    ) -> HydrangeaProjectKeyBundle {
        HydrangeaProjectKeyBundle(
            producerDeviceID: producer,
            producerRevision: revision,
            revisedAt: Date(timeIntervalSinceReferenceDate: revisedAt),
            projects: projects)
    }

    private func merge(
        _ bundle: HydrangeaProjectKeyBundle,
        into store: HydrangeaRunnerProjectKeyStore
    ) throws -> HydrangeaProjectKeyMergeOutcome {
        try store.merge(
            bundle,
            outerUpdatedAt: bundle.revisedAt,
            authenticatedProducerDeviceID: bundle.producerDeviceID)
    }

    @Test func mergeIsAdditiveIdempotentAndOmissionNeverDeletes() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(
            home: root, now: { Date(timeIntervalSinceReferenceDate: 1_000) })
        let first = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])

        let initial = try merge(first, into: store)
        #expect(initial.changed)
        #expect(initial.added == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        ])
        let firstStamp = initial.aggregateRevisedAt

        let replay = try merge(first, into: store)
        #expect(!replay.changed)
        #expect(replay.aggregateRevisedAt == firstStamp)

        let omission = bundle(
            producer: "producer-a", revision: 2, revisedAt: 20,
            projects: [project(projectB, [(1, 0x22)], active: 1, revisedAt: 20)])
        let afterOmission = try merge(omission, into: store)
        #expect(afterOmission.available == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1),
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1),
        ])

        let rotation = bundle(
            producer: "producer-a", revision: 3, revisedAt: 30,
            projects: [project(
                projectA, [(2, 0x33), (1, 0x11)], active: 2, revisedAt: 30)])
        let afterRotation = try merge(rotation, into: store)
        #expect(afterRotation.added == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2)
        ])
        #expect(store.keyBytes(projectUUID: projectA, generation: 1)
            == Data(repeating: 0x11, count: 32))
        #expect(store.keyBytes(projectUUID: projectA, generation: 2)
            == Data(repeating: 0x33, count: 32))
    }

    @Test func staleForkTimestampAndSlotConflictsFailClosedAtomically() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let accepted = bundle(
            producer: "producer-a", revision: 2, revisedAt: 20,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 20)])
        _ = try merge(accepted, into: store)
        let acceptedBytes = store.currentPlaintext()

        let stale = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectB, [(1, 0x22)], active: 1, revisedAt: 10)])
        #expect(!(try merge(stale, into: store)).changed)
        #expect(store.keyBytes(projectUUID: projectB, generation: 1) == nil)

        let fork = bundle(
            producer: "producer-a", revision: 2, revisedAt: 20,
            projects: [project(projectB, [(1, 0x22)], active: 1, revisedAt: 20)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerRevisionFork) {
            try merge(fork, into: store)
        }

        let badTimestamp = bundle(
            producer: "producer-a", revision: 3, revisedAt: 20,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 20)])
        #expect(throws: HydrangeaProjectKeyStoreError.producerTimestampDidNotAdvance) {
            try merge(badTimestamp, into: store)
        }

        let conflicting = bundle(
            producer: "producer-b", revision: 1, revisedAt: 30,
            projects: [project(projectA, [(1, 0x99)], active: 1, revisedAt: 30)])
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: projectA, generation: 1)) {
            try merge(conflicting, into: store)
        }
        #expect(store.currentPlaintext() == acceptedBytes)
        #expect(store.keyBytes(projectUUID: projectA, generation: 1)
            == Data(repeating: 0x11, count: 32))

        #expect(throws: HydrangeaProjectKeyStoreError.authenticatedProducerMismatch) {
            try store.merge(
                accepted,
                outerUpdatedAt: accepted.revisedAt,
                authenticatedProducerDeviceID: "somebody-else")
        }
        #expect(throws: HydrangeaProjectKeyStoreError.outerUpdatedAtMismatch) {
            try store.merge(
                accepted,
                outerUpdatedAt: accepted.revisedAt.addingTimeInterval(1),
                authenticatedProducerDeviceID: accepted.producerDeviceID)
        }
    }

    @Test func tombstoneSuppressesOldKeysRetainsConflictEvidenceAndAllowsReenrollment() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let initial = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(
                projectA, [(1, 0x11), (2, 0x22)], active: 2, revisedAt: 10)])
        _ = try merge(initial, into: store)

        let tombstone = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(
                projectA, [], active: 1, revisedAt: 20, revokedThrough: 1)])
        let revoked = try merge(tombstone, into: store)
        #expect(revoked.removed == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        ])
        #expect(store.keyBytes(projectUUID: projectA, generation: 1) == nil)
        #expect(store.keyBytes(projectUUID: projectA, generation: 2)
            == Data(repeating: 0x22, count: 32))

        let suppressedConflict = bundle(
            producer: "producer-c", revision: 1, revisedAt: 30,
            projects: [project(
                projectA, [(1, 0xFF)], active: 1, revisedAt: 30, revokedThrough: 1)])
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: projectA, generation: 1)) {
            try merge(suppressedConflict, into: store)
        }

        let reenrolled = bundle(
            producer: "producer-b", revision: 2, revisedAt: 40,
            projects: [project(
                projectA, [(3, 0x33)], active: 3, revisedAt: 40, revokedThrough: 1)])
        let outcome = try merge(reenrolled, into: store)
        #expect(outcome.added == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 3)
        ])
        #expect(outcome.available.map(\.generation) == [2, 3])
    }

    @Test func runnerPathRepairsPermissionsAndSurvivesAtomicReplacement() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let first = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])
        _ = try merge(first, into: store)

        let directory = root.appendingPathComponent(".nucleic", isDirectory: true)
        let file = root.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #if !os(Windows)
        func mode(_ url: URL) throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return try #require((attributes[.posixPermissions] as? NSNumber)?.intValue) & 0o777
        }
        #expect(try mode(directory) == 0o700)
        #expect(try mode(file) == 0o600)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777], ofItemAtPath: directory.path)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666], ofItemAtPath: file.path)

        let restarted = HydrangeaRunnerProjectKeyStore(home: root)
        #expect(restarted.keyBytes(projectUUID: projectA, generation: 1) != nil)
        #expect(try mode(directory) == 0o700)
        #expect(try mode(file) == 0o600)
        #endif

        let second = bundle(
            producer: "producer-a", revision: 2, revisedAt: 20,
            projects: [project(
                projectA, [(1, 0x11), (2, 0x22)], active: 2, revisedAt: 20)])
        _ = try merge(second, into: store)
        #if !os(Windows)
        #expect(try mode(directory) == 0o700)
        #expect(try mode(file) == 0o600)
        #endif
    }

    @Test func processLockPreventsConcurrentStoreInstancesFromLosingUpdates() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stores = (0..<12).map { _ in HydrangeaRunnerProjectKeyStore(home: root) }
        var bundles: [HydrangeaProjectKeyBundle] = []
        for index in 0..<12 {
            let uuidString = String(format:
                "00000000-0000-0000-0000-%012X", index + 1)
            let uuid = UUID(uuidString: uuidString)!
            let item = project(
                uuid, [(1, UInt8(index + 1))], active: 1,
                revisedAt: TimeInterval(index + 1))
            bundles.append(bundle(
                producer: "producer-\(index)", revision: 1,
                revisedAt: TimeInterval(index + 1),
                projects: [item]))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in bundles.indices {
                let item = bundles[index]
                let store = stores[index]
                group.addTask {
                    _ = try store.merge(
                        item,
                        outerUpdatedAt: item.revisedAt,
                        authenticatedProducerDeviceID: item.producerDeviceID)
                }
            }
            try await group.waitForAll()
        }
        #expect(stores[0].availableKeyGenerations().count == 12)
    }

    /// The producer side of the same rule. Rotation is a transaction — mark `n+1` active, then
    /// revoke through `n` (§5.2) — and this slice lands the primitives without a caller that
    /// drives them. Each one refuses the step that would leave the inventory with no valid active
    /// generation, because the only way to paper over that is the silent rotation slice 4 must
    /// never perform.
    @Test func inventoryRefusesToStrandOrRewindTheActiveGeneration() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventory = HydrangeaProjectKeyProducerInventory(
            root: root.appendingPathComponent("durability", isDirectory: true),
            now: { Date(timeIntervalSinceReferenceDate: 6_000) })
        let key1 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x22, count: 32))
        let key3 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x33, count: 32))
        let keys: [UInt64: HydrangeaCrypto.ProjectKey] = [1: key1, 2: key2, 3: key3]
        let everyKey: @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey? = {
            _, generation in keys[generation]
        }

        #expect(try inventory.recordAvailable(projectUUID: projectA, generation: 1, key: key1))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 2, key: key2))

        // Revoking the standing active while a provisioned successor is live: the `markActive`
        // has to come first.
        #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectA, generation: 1)) {
            try inventory.recordRevoked(projectUUID: projectA, throughGeneration: 1)
        }
        // A generation nobody provisioned is not a rotation target.
        #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectA, generation: 4)) {
            try inventory.markActive(projectUUID: projectA, generation: 4)
        }

        #expect(try inventory.markActive(projectUUID: projectA, generation: 2))
        // Monotonic: walking the pointer backwards would put freshly produced content on a
        // generation the fleet is being walked off, and make the marker order-dependent rather
        // than a commitment.
        #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectA, generation: 1)) {
            try inventory.markActive(projectUUID: projectA, generation: 1)
        }
        #expect(!(try inventory.markActive(projectUUID: projectA, generation: 2)))
        #expect(try inventory.recordRevoked(projectUUID: projectA, throughGeneration: 1))

        let rotated = try #require(try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: everyKey))
        #expect(rotated.projects[0].activeGeneration == 2)
        #expect(rotated.projects[0].generations.map(\.generation) == [2])
        #expect(rotated.projects[0].revokedThroughGeneration == 1)

        // Export fails closed when custody cannot answer for the active generation. Substituting
        // the greatest exportable one here would rotate the whole fleet as a side effect of a key
        // simply failing to be readable.
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 3, key: key3))
        let withoutActive: @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey? = {
            _, generation in generation == 2 ? nil : keys[generation]
        }
        #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectA, generation: 2)) {
            try inventory.bundle(producerDeviceID: "producer-a", keyProvider: withoutActive)
        }
        // A total custody miss is the same export failure, not the genuinely-empty `nil` case.
        #expect(throws: HydrangeaProjectKeyStoreError.unavailableActiveGeneration(
            projectUUID: projectA, generation: 2)) {
            try inventory.bundle(producerDeviceID: "producer-a") { _, _ in nil }
        }
        let complete = try #require(try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: everyKey))
        #expect(complete.projects[0].activeGeneration == 2)
        #expect(complete.projects[0].generations.map(\.generation) == [2, 3])
    }

    @Test func failedRunnerRewritePreservesCommittedRevisionAndTombstone() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        _ = try merge(
            bundle(
                producer: "producer-a", revision: 1, revisedAt: 10,
                projects: [project(
                    projectA, [(1, 0x11), (2, 0x22)], active: 2, revisedAt: 10)]),
            into: store)
        _ = try merge(
            bundle(
                producer: "producer-a", revision: 2, revisedAt: 20,
                projects: [project(
                    projectA, [(2, 0x22)], active: 2, revisedAt: 20,
                    revokedThrough: 1)]),
            into: store)
        let before = try #require(store.currentPlaintext())
        let revisions = store.landedProducerRevisions()
        let aggregate = root.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")

        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { path in
                guard path == aggregate.path else { return }
                throw NSError(domain: "HydrangeaProjectKeyBundleStoreTests", code: 31)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        do {
            _ = try merge(
                bundle(
                    producer: "producer-a", revision: 3, revisedAt: 30,
                    projects: [project(
                        projectA, [(2, 0x22), (3, 0x33)], active: 3,
                        revisedAt: 30, revokedThrough: 1)]),
                into: store)
            Issue.record("expected a pre-rename write failure")
        } catch let error as SecretFileError {
            guard case .notCommitted = error else {
                Issue.record("expected notCommitted, got \(error)")
                return
            }
        }

        #expect(try Data(contentsOf: aggregate) == before)
        #expect(store.currentPlaintext() == before)
        #expect(store.landedProducerRevisions() == revisions)
        #expect(store.keyBytes(projectUUID: projectA, generation: 1) == nil)
        #expect(store.keyBytes(projectUUID: projectA, generation: 2)
            == Data(repeating: 0x22, count: 32))
        #expect(store.keyBytes(projectUUID: projectA, generation: 3) == nil)
    }

    @Test func advisoryLockFailureLeavesStoreUnchanged() throws {
        #if os(Windows)
        return
        #else
        let root = try temporaryRoot()
        let lockDiagnostics = LockedPaths()
        HydrangeaProjectKeyStoreLockDiagnosticSink.resetDiagnosticsForTesting(
            forRole: .runnerAggregate)
        let diagnosticObserver = HydrangeaProjectKeyStoreLockDiagnosticSink.installTestingObserver {
            diagnostic in
            lockDiagnostics.append("\(diagnostic.role.rawValue):\(diagnostic.errno)")
        }
        defer {
            HydrangeaProjectKeyStoreLockDiagnosticSink.removeTestingObserver(diagnosticObserver)
            HydrangeaAdvisoryDirectoryLock.installTestingHooks(nil, forPathPrefix: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let accepted = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])
        _ = try merge(accepted, into: store)
        let file = root.appendingPathComponent(".nucleic/hydrangea-project-keys.json")
        let before = try Data(contentsOf: file)
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(.init(flock: { _, _ in
            errno = EACCES
            return -1
        }), forPathPrefix: root.path)
        #expect(store.currentPlaintext() == nil)
        #expect(store.availableKeyGenerations().isEmpty)
        #expect(lockDiagnostics.values == ["runner-aggregate:\(EACCES)"])
        let refused = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(projectB, [(1, 0x22)], active: 1, revisedAt: 20)])
        #expect(throws: (any Error).self) { _ = try merge(refused, into: store) }
        HydrangeaAdvisoryDirectoryLock.installTestingHooks(nil, forPathPrefix: root.path)
        #expect(try Data(contentsOf: file) == before)
        #expect(store.landedProducerRevisions() == ["producer-a": 1])
        #endif
    }
}
