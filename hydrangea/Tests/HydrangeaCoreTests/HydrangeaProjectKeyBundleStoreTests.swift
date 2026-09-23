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

    private final class LockedSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64

        init(startingAt value: UInt64) { self.value = value }

        func take() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            defer { value += 1 }
            return value
        }
    }

    private final class OneShot: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false

        func take() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !fired else { return false }
            fired = true
            return true
        }
    }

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

    #if !os(Windows)
    private enum CrossProcessAction: String {
        case mergeProducerA
        case mergeProducerB
        case recordGenerationThree
        case revokeGenerationOne
    }

    private struct CrossProcessChild {
        let process: Process
        let input: FileHandle
        let output: FileHandle
    }

    private static let crossProcessActionEnvironment =
        "HYDRANGEA_PROJECT_KEY_STORE_CROSS_PROCESS_ACTION"
    private static let crossProcessRootEnvironment =
        "HYDRANGEA_PROJECT_KEY_STORE_CROSS_PROCESS_ROOT"

    private func runCrossProcessChildIfRequested() throws -> Bool {
        let environment = ProcessInfo.processInfo.environment
        guard let actionName = environment[Self.crossProcessActionEnvironment],
              let action = CrossProcessAction(rawValue: actionName),
              let rootPath = environment[Self.crossProcessRootEnvironment]
        else { return false }

        FileHandle.standardOutput.write(Data([0]))
        guard FileHandle.standardInput.readData(ofLength: 1).count == 1 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        }

        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        switch action {
        case .mergeProducerA:
            let fromA = bundle(
                producer: "producer-a", revision: 1, revisedAt: 10,
                projects: [project(projectA, [(1, 0xA1)], active: 1, revisedAt: 10)])
            _ = try merge(fromA, into: HydrangeaRunnerProjectKeyStore(home: root))
        case .mergeProducerB:
            let fromB = bundle(
                producer: "producer-b", revision: 1, revisedAt: 20,
                projects: [project(projectB, [(1, 0xB1)], active: 1, revisedAt: 20)])
            _ = try merge(fromB, into: HydrangeaRunnerProjectKeyStore(home: root))
        case .recordGenerationThree:
            let key = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x33, count: 32))
            _ = try HydrangeaProjectKeyProducerInventory(root: root)
                .recordRotationProvisioned(projectUUID: projectA, generation: 3, key: key)
        case .revokeGenerationOne:
            _ = try HydrangeaProjectKeyProducerInventory(root: root)
                .recordRevoked(projectUUID: projectA, throughGeneration: 1)
        }
        return true
    }

    /// Re-running one test in a child process is spelled differently on each platform, and
    /// getting it wrong is silent: on Darwin `CommandLine.arguments[0]` is SwiftPM's
    /// `swiftpm-testing-helper`, which merely hosts the `.xctest` bundle. Handed `--filter`
    /// alone it exits 0 having run nothing — so these cross-process merges passed without ever
    /// starting a second process — and the bundle itself is an `MH_BUNDLE` that cannot be
    /// executed directly. The helper only runs anything once it is told which bundle to load,
    /// so the child is given `--test-bundle-path` first. On Linux `arguments[0]` is the test
    /// executable itself and re-execing it with a filter is enough.
    private static func childArguments(filter: String) throws -> [String] {
        #if canImport(Darwin)
        guard let bundlePath = testBundlePath() else {
            throw NSError(
                domain: "HydrangeaProjectKeyBundleStoreTests.ChildLaunch", code: Int(ENOENT))
        }
        return [
            "--test-bundle-path", bundlePath,
            "--testing-library", "swift-testing",
            "--filter", filter,
        ]
        #else
        return ["--filter", filter, "--testing-library", "swift-testing"]
        #endif
    }

    #if canImport(Darwin)
    private final class TestBundleAnchor {}

    /// Prefer the bundle path this process was itself launched with; fall back to the bundle
    /// that contains these tests.
    private static func testBundlePath() -> String? {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--test-bundle-path"),
           arguments.index(after: flag) < arguments.endIndex {
            return arguments[arguments.index(after: flag)]
        }
        let anchored = Bundle(for: TestBundleAnchor.self).bundlePath
        if anchored.hasSuffix(".xctest") { return anchored }
        return Bundle.allBundles.first { $0.bundlePath.hasSuffix(".xctest") }?.bundlePath
    }
    #endif

    private func runConcurrentChildren(
        actions: [CrossProcessAction],
        root: URL,
        testFilter: String
    ) throws {
        func spawn(_ action: CrossProcessAction) throws -> CrossProcessChild {
            let process = Process()
            let input = Pipe()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = try Self.childArguments(filter: testFilter)
            var environment = ProcessInfo.processInfo.environment
            environment[Self.crossProcessActionEnvironment] = action.rawValue
            environment[Self.crossProcessRootEnvironment] = root.path
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            process.standardError = output
            try process.run()
            input.fileHandleForReading.closeFile()
            output.fileHandleForWriting.closeFile()
            return CrossProcessChild(
                process: process,
                input: input.fileHandleForWriting,
                output: output.fileHandleForReading)
        }

        func waitUntilReady(_ child: CrossProcessChild) throws {
            while true {
                guard let data = try child.output.read(upToCount: 1), !data.isEmpty else {
                    child.process.waitUntilExit()
                    throw NSError(
                        domain: "HydrangeaProjectKeyBundleStoreTests.CrossProcessChild",
                        code: Int(child.process.terminationStatus))
                }
                if data.first == 0 { return }
            }
        }

        var children: [CrossProcessChild] = []
        defer {
            for child in children {
                if child.process.isRunning { child.process.terminate() }
                child.input.closeFile()
                child.output.closeFile()
            }
        }
        for action in actions {
            children.append(try spawn(action))
        }
        for child in children { try waitUntilReady(child) }
        // Every child has announced itself and is parked on the release byte with its merge still
        // ahead of it. A child that never started, or that had already exited, would not be
        // running here — so the releases below really do put the merges in flight together.
        #expect(children.allSatisfy { $0.process.isRunning })
        for child in children { child.input.write(Data([1])) }
        for child in children {
            child.process.waitUntilExit()
            #expect(child.process.terminationReason == .exit)
            #expect(child.process.terminationStatus == 0)
        }
    }
    #endif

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

    /// The aggregate's active pointer, read back out of the canonical bytes. The store's own API
    /// deliberately exposes the live set rather than the pointer — nothing decrypts by it — but the
    /// pointer is exactly what a cross-producer tombstone used to strand on a dead generation.
    private struct AggregateProbe: Decodable {
        struct Project: Decodable {
            let projectUUID: UUID
            let activeGeneration: UInt64
            let revokedThroughGeneration: UInt64?
        }
        let projects: [Project]
    }

    private func probe(
        _ store: HydrangeaRunnerProjectKeyStore
    ) throws -> [UUID: AggregateProbe.Project] {
        let plaintext = try #require(store.currentPlaintext())
        let decoded = try JSONDecoder().decode(AggregateProbe.self, from: plaintext)
        return Dictionary(uniqueKeysWithValues: decoded.projects.map { ($0.projectUUID, $0) })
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

    @Test func distinctProducerMergeIsArrivalOrderIndependent() throws {
        let firstRoot = try temporaryRoot()
        let secondRoot = try temporaryRoot()
        defer {
            try? FileManager.default.removeItem(at: firstRoot)
            try? FileManager.default.removeItem(at: secondRoot)
        }
        let firstStore = HydrangeaRunnerProjectKeyStore(
            home: firstRoot, now: { Date(timeIntervalSinceReferenceDate: 2_000) })
        let secondStore = HydrangeaRunnerProjectKeyStore(
            home: secondRoot, now: { Date(timeIntervalSinceReferenceDate: 2_000) })
        let fromA = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])
        let fromB = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(projectA, [(2, 0x22)], active: 2, revisedAt: 20)])

        _ = try merge(fromA, into: firstStore)
        _ = try merge(fromB, into: firstStore)
        _ = try merge(fromB, into: secondStore)
        _ = try merge(fromA, into: secondStore)

        #expect(firstStore.availableKeyGenerations() == secondStore.availableKeyGenerations())
        #expect(firstStore.currentPlaintext() == secondStore.currentPlaintext())
        #expect(firstStore.digest() == secondStore.digest())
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

    @Test func preflightIsPureAndNamesOnlyTheSlotsAValidatedMergeWillTombstone() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let initial = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(
                projectA, [(1, 0x11), (2, 0x22)], active: 2, revisedAt: 10)])
        _ = try merge(initial, into: store)
        let before = try #require(store.currentPlaintext())

        let tombstone = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(
                projectA, [], active: 1, revisedAt: 20, revokedThrough: 1)])
        let plan = try store.preflightMerge(
            tombstone, authenticatedProducerDeviceID: "producer-b")
        #expect(plan.changed)
        #expect(plan.tombstoned == [HydrangeaDecryptableProjectKey(
            projectUUID: projectA, generation: 1)])
        #expect(plan.stateDigest == store.digest())
        #expect(store.currentPlaintext() == before)

        let conflicting = bundle(
            producer: "producer-c", revision: 1, revisedAt: 30,
            projects: [project(
                projectA, [(2, 0x99)], active: 2, revisedAt: 30,
                revokedThrough: 1)])
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: projectA, generation: 2)) {
            try store.preflightMerge(
                conflicting, authenticatedProducerDeviceID: "producer-c")
        }
        #expect(store.currentPlaintext() == before)

        let outcome = try store.merge(
            tombstone,
            outerUpdatedAt: tombstone.revisedAt,
            authenticatedProducerDeviceID: tombstone.producerDeviceID,
            preflight: plan)
        #expect(outcome.removed == plan.tombstoned)
        let replay = try store.preflightMerge(
            tombstone, authenticatedProducerDeviceID: "producer-b")
        #expect(!replay.changed)
        #expect(replay.tombstoned.isEmpty)
        #expect(replay.stateDigest == store.digest())
    }

    @Test func tokenizedMergeRefusesWhenAggregateChangedAfterPreflight() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        _ = try merge(
            bundle(
                producer: "producer-a", revision: 1, revisedAt: 10,
                projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)]),
            into: store)
        let candidate = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(projectA, [], active: 1, revisedAt: 20, revokedThrough: 1)])
        let plan = try store.preflightMerge(
            candidate, authenticatedProducerDeviceID: candidate.producerDeviceID)

        _ = try merge(
            bundle(
                producer: "producer-c", revision: 1, revisedAt: 30,
                projects: [project(projectB, [(1, 0x22)], active: 1, revisedAt: 30)]),
            into: store)
        let afterInterveningMerge = store.currentPlaintext()

        #expect(throws: HydrangeaProjectKeyStoreError.aggregateChangedSincePreflight) {
            try store.merge(
                candidate,
                outerUpdatedAt: candidate.revisedAt,
                authenticatedProducerDeviceID: candidate.producerDeviceID,
                preflight: plan)
        }
        #expect(store.currentPlaintext() == afterInterveningMerge)
        #expect(store.keyBytes(projectUUID: projectA, generation: 1)
            == Data(repeating: 0x11, count: 32))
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

    @Test func producerInventoryPersistsOnlyFingerprintsAndContentGatesEveryEvent() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("durability", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(
            root: inventoryRoot,
            now: { Date(timeIntervalSinceReferenceDate: 5_000) })
        let key1 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x22, count: 32))
        let keys: [UInt64: HydrangeaCrypto.ProjectKey] = [1: key1, 2: key2]
        let keyProvider: @Sendable (UUID, UInt64) -> HydrangeaCrypto.ProjectKey? = {
            _, generation in keys[generation]
        }

        #expect(try inventory.recordAvailable(
            projectUUID: projectA, generation: 1, key: key1))
        #expect(!(try inventory.recordAvailable(
            projectUUID: projectA, generation: 1, key: key1)))
        let firstBundle = try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: keyProvider)
        let first = try #require(firstBundle)
        #expect(first.producerRevision == 1)
        #expect(first.projects[0].activeGeneration == 1)
        let repeatedBundle = try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: keyProvider)
        #expect(repeatedBundle == first)

        #expect(try inventory.recordRecovered(
            projectUUID: projectA, generation: 1, key: key1))
        #expect(!(try inventory.recordRecovered(
            projectUUID: projectA, generation: 1, key: key1)))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 2, key: key2))
        let provisionedBundle = try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: keyProvider)
        let provisioned = try #require(provisionedBundle)
        #expect(provisioned.producerRevision == 3)
        #expect(provisioned.projects[0].activeGeneration == 1)
        #expect(provisioned.projects[0].generations.map(\.generation) == [1, 2])

        #expect(try inventory.markActive(projectUUID: projectA, generation: 2))
        #expect(!(try inventory.markActive(projectUUID: projectA, generation: 2)))
        #expect(try inventory.recordRevoked(projectUUID: projectA, throughGeneration: 1))
        #expect(!(try inventory.recordRevoked(projectUUID: projectA, throughGeneration: 1)))
        let revokedBundle = try inventory.bundle(
            producerDeviceID: "producer-a", keyProvider: keyProvider)
        let revoked = try #require(revokedBundle)
        #expect(revoked.producerRevision == 5)
        #expect(revoked.projects[0].generations.map(\.generation) == [2])
        #expect(revoked.projects[0].revokedThroughGeneration == 1)

        let inventoryFile = inventoryRoot
            .appendingPathComponent("project-key-bundle-inventory.json")
        let persisted = try Data(contentsOf: inventoryFile)
        #expect(persisted.range(of: key1.bytes) == nil)
        #expect(persisted.range(of: key2.bytes) == nil)
        let persistedText = try #require(String(data: persisted, encoding: .utf8))
        #expect(!persistedText.contains(key1.bytes.base64EncodedString()))
        #expect(!persistedText.contains(key2.bytes.base64EncodedString()))
        #if !os(Windows)
        let rootMode = try #require((try FileManager.default.attributesOfItem(
            atPath: inventoryRoot.path)[.posixPermissions] as? NSNumber)?.intValue) & 0o777
        let fileMode = try #require((try FileManager.default.attributesOfItem(
            atPath: inventoryFile.path)[.posixPermissions] as? NSNumber)?.intValue) & 0o777
        #expect(rootMode == 0o700)
        #expect(fileMode == 0o600)
        #endif

        let beforeConflict = persisted
        let conflicting = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x99, count: 32))
        #expect(throws: HydrangeaProjectKeyStoreError.generationConflict(
            projectUUID: projectA, generation: 1)) {
            try inventory.recordAvailable(
                projectUUID: projectA, generation: 1, key: conflicting)
        }
        #expect(try Data(contentsOf: inventoryFile) == beforeConflict)
    }

    @Test func revokedGenerationReconstructionDistinguishesAbsentFromCorruptInventory() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("durability", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)

        #expect(try inventory.revokedKeyGenerations().isEmpty)

        try FileManager.default.createDirectory(
            at: inventoryRoot, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(
            to: inventoryRoot.appendingPathComponent("project-key-bundle-inventory.json"))
        #expect(throws: HydrangeaProjectKeyStoreError.corruptStore) {
            try inventory.revokedKeyGenerations()
        }
    }

    @Test func heldGenerationCensusIncludesActiveRetainedAndRevokedIdentities() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventory = HydrangeaProjectKeyProducerInventory(
            root: root.appendingPathComponent("durability", isDirectory: true))
        let key1 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x22, count: 32))
        let key3 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x33, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: projectB, generation: 1, key: key1))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectB, generation: 2, key: key2))
        #expect(try inventory.markActive(projectUUID: projectB, generation: 2))
        #expect(try inventory.recordRevoked(projectUUID: projectB, throughGeneration: 1))
        #expect(try inventory.recordAvailable(
            projectUUID: projectA, generation: 3, key: key3))

        #expect(try inventory.heldKeyGenerations() == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 3),
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 1),
            HydrangeaDecryptableProjectKey(projectUUID: projectB, generation: 2),
        ])
    }

    @Test func heldGenerationCensusThrowsForCorruptInventory() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("durability", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)
        #expect(try inventory.heldKeyGenerations().isEmpty)
        try FileManager.default.createDirectory(
            at: inventoryRoot, withIntermediateDirectories: true)
        try Data("not-json".utf8).write(
            to: inventoryRoot.appendingPathComponent("project-key-bundle-inventory.json"))
        #expect(throws: HydrangeaProjectKeyStoreError.corruptStore) {
            try inventory.heldKeyGenerations()
        }
    }

    /// A tombstone from one producer can suppress the generation *every* producer calls active
    /// while a higher one stays live: the producer that revoked never saw the successor, so
    /// neither assertion survives the merge. Leaving the pointer on the dead generation wrote an
    /// aggregate that every later load rejected as corrupt — one valid revoke bricked a runner's
    /// whole key file. The pointer is now resolved over the complete candidate, which has to give
    /// the same answer whichever order the three bundles arrive in.
    @Test func tombstonedActivePointerResolvesForwardInEitherArrivalOrder() throws {
        let forwardRoot = try temporaryRoot()
        let reverseRoot = try temporaryRoot()
        defer {
            try? FileManager.default.removeItem(at: forwardRoot)
            try? FileManager.default.removeItem(at: reverseRoot)
        }
        let forward = HydrangeaRunnerProjectKeyStore(
            home: forwardRoot, now: { Date(timeIntervalSinceReferenceDate: 3_000) })
        let reverse = HydrangeaRunnerProjectKeyStore(
            home: reverseRoot, now: { Date(timeIntervalSinceReferenceDate: 3_000) })

        let enrolment = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])
        // Generation 2 is provisioned but not committed: the fleet rotation transaction marks it
        // active separately (§5.2), so this producer still calls generation 1 active and still
        // distributes it. A bundle always carries every generation it has not revoked — one that
        // named an active generation it omitted would not survive the DTO's own validation.
        let provisioned = bundle(
            producer: "producer-b", revision: 1, revisedAt: 20,
            projects: [project(projectA, [(1, 0x11), (2, 0x22)], active: 1, revisedAt: 20)])
        // And a third producer revokes through 1 — the generation both of the above call active.
        let tombstone = bundle(
            producer: "producer-c", revision: 1, revisedAt: 30,
            projects: [project(projectA, [], active: 1, revisedAt: 30, revokedThrough: 1)])

        #expect(throws: Never.self) { try merge(enrolment, into: forward) }
        #expect(throws: Never.self) { try merge(provisioned, into: forward) }
        #expect(throws: Never.self) { try merge(tombstone, into: forward) }

        // Reverse order puts the project through the fully-tombstoned state — no live generation
        // at all — before the successor arrives to rescue it.
        #expect(throws: Never.self) { try merge(enrolment, into: reverse) }
        #expect(throws: Never.self) { try merge(tombstone, into: reverse) }
        #expect(throws: Never.self) { try merge(provisioned, into: reverse) }

        for store in [forward, reverse] {
            let project = try #require(try probe(store)[projectA])
            #expect(project.activeGeneration == 2)
            #expect(project.revokedThroughGeneration == 1)
            #expect(store.availableKeyGenerations() == [
                HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2)
            ])
            #expect(store.keyBytes(projectUUID: projectA, generation: 1) == nil)
            #expect(store.keyBytes(projectUUID: projectA, generation: 2)
                == Data(repeating: 0x22, count: 32))
        }
        #expect(forward.currentPlaintext() == reverse.currentPlaintext())
        #expect(forward.digest() == reverse.digest())

        // The written file is one a fresh process accepts. The old aggregate decoded fine and then
        // failed the load's own active-generation rule, so every read after the revoke returned
        // nothing at all — including the generations the device was still entitled to.
        let rebooted = HydrangeaRunnerProjectKeyStore(home: forwardRoot)
        #expect(rebooted.currentPlaintext() == forward.currentPlaintext())
        #expect(rebooted.keyBytes(projectUUID: projectA, generation: 2)
            == Data(repeating: 0x22, count: 32))
    }

    /// Revision 0 is the inventory's "nothing recorded yet" sentinel (§2.4), so a nonempty bundle
    /// claiming it never came from a producer — and it sorts below every stored producer clock, so
    /// the stale-revision rule would replay it forever without ever calling it a fork. The store
    /// re-runs the codec's rules on the decoded value, so handing it one already decoded does not
    /// get past the boundary either.
    @Test func revisionZeroBundlesNeverReachTheAggregate() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let forged = bundle(
            producer: "producer-a", revision: 0, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])

        #expect(throws: HydrangeaProjectKeyBundleValidationError.invalidProducerRevision(0)) {
            try merge(forged, into: store)
        }
        #expect(store.currentPlaintext() == nil)
        #expect(store.availableKeyGenerations().isEmpty)
        #expect(store.keyBytes(projectUUID: projectA, generation: 1) == nil)
    }

    /// Removing the aggregate is a revocation primitive — `leaveMesh`, a membership revoke, a
    /// deprovision — so a removal that did not happen is reported rather than swallowed.
    @Test func removingTheAggregateProvesItIsGone() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        _ = try merge(
            bundle(
                producer: "producer-a", revision: 1, revisedAt: 10,
                projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)]),
            into: store)

        let synchronized = LockedPaths()
        SecretFile.installTestingHooks(
            .init(beforeParentDirectorySync: { synchronized.append($0) }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        #expect(try store.removeAll())
        #expect(!FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".nucleic/hydrangea-project-keys.json").path))
        #expect(synchronized.values == [
            root.appendingPathComponent(".nucleic/hydrangea-project-keys.json").path
        ])
        #expect(store.availableKeyGenerations().isEmpty)
        // A replay is not a failure: nothing was there, and nothing throws.
        #expect(!(try store.removeAll()))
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

    @Test func exportRetriesAfterProviderRecoveryAndIncludesRecoveredGeneration() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventory = HydrangeaProjectKeyProducerInventory(
            root: root.appendingPathComponent("durability", isDirectory: true))
        let key1 = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x22, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: projectA, generation: 1, key: key1))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 2, key: key2))
        let revisionBefore = try #require(inventory.producerRevision())
        let recovery = OneShot()

        let maybeExported = try inventory.bundle(
            producerDeviceID: "producer-a"
        ) { uuid, generation -> HydrangeaCrypto.ProjectKey? in
            if generation == 2, recovery.take() {
                _ = try! inventory.recordRecovered(
                    projectUUID: uuid, generation: 2, key: key2)
            }
            if generation == 1 { return key1 }
            if generation == 2 { return key2 }
            return nil
        }
        let exported = try #require(maybeExported)

        #expect(inventory.producerRevision() == revisionBefore + 1)
        #expect(exported.producerRevision == revisionBefore + 1)
        #expect(exported.projects.count == 1)
        #expect(exported.projects[0].generations.map(\.generation) == [1, 2])
    }

    @Test func exportThrowsAfterThreeInventoryChanges() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventory = HydrangeaProjectKeyProducerInventory(
            root: root.appendingPathComponent("durability", isDirectory: true))
        let initial = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x01, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: projectA, generation: 1, key: initial))
        let nextMutation = LockedSequence(startingAt: 2)

        #expect(throws: HydrangeaProjectKeyStoreError.inventoryChangedDuringExport) {
            try inventory.bundle(producerDeviceID: "producer-a") { uuid, generation in
                let next = nextMutation.take()
                let newlyRecovered = try! HydrangeaCrypto.ProjectKey(
                    bytes: Data(repeating: UInt8(next), count: 32))
                _ = try! inventory.recordRecovered(
                    projectUUID: uuid, generation: next, key: newlyRecovered)
                return try! HydrangeaCrypto.ProjectKey(
                    bytes: Data(repeating: UInt8(generation), count: 32))
            }
        }
    }

    @Test func runnerAggregateHardeningFailureLeavesNoReadableFile() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        let incoming = bundle(
            producer: "producer-a", revision: 1, revisedAt: 10,
            projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)])
        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { _ in
                throw NSError(domain: "HydrangeaProjectKeyBundleStoreTests", code: 1)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        #expect(throws: (any Error).self) {
            try merge(incoming, into: store)
        }
        let aggregate = root.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        #expect(!FileManager.default.fileExists(atPath: aggregate.path))
        let entries = try FileManager.default.contentsOfDirectory(
            atPath: aggregate.deletingLastPathComponent().path)
        #expect(entries.isEmpty)
    }

    @Test func producerInventoryHardeningFailureLeavesNoReadableFile() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("durability", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)
        let key = try HydrangeaCrypto.ProjectKey(
            bytes: Data(repeating: 0x22, count: 32))
        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { _ in
                throw NSError(domain: "HydrangeaProjectKeyBundleStoreTests", code: 2)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        #expect(throws: (any Error).self) {
            try inventory.recordAvailable(projectUUID: projectA, generation: 1, key: key)
        }
        let inventoryFile = inventoryRoot.appendingPathComponent(
            "project-key-bundle-inventory.json")
        #expect(!FileManager.default.fileExists(atPath: inventoryFile.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: inventoryRoot.path)
        #expect(entries.isEmpty)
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

    @Test func failedInventoryRewritePreservesCommittedRevisionAndTombstone() throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("durability", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)
        let key1 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x22, count: 32))
        let key3 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x33, count: 32))
        #expect(try inventory.recordAvailable(projectUUID: projectA, generation: 1, key: key1))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 2, key: key2))
        #expect(try inventory.markActive(projectUUID: projectA, generation: 2))
        #expect(try inventory.recordRevoked(projectUUID: projectA, throughGeneration: 1))
        let inventoryFile = inventoryRoot.appendingPathComponent(
            "project-key-bundle-inventory.json")
        let before = try Data(contentsOf: inventoryFile)
        let revision = inventory.producerRevision()
        let revoked = try inventory.revokedKeyGenerations()

        SecretFile.installTestingHooks(
            .init(beforeSecureWriteModeSet: { path in
                guard path == inventoryFile.path else { return }
                throw NSError(domain: "HydrangeaProjectKeyBundleStoreTests", code: 32)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        do {
            _ = try inventory.recordRotationProvisioned(
                projectUUID: projectA, generation: 3, key: key3)
            Issue.record("expected a pre-rename write failure")
        } catch let error as SecretFileError {
            guard case .notCommitted = error else {
                Issue.record("expected notCommitted, got \(error)")
                return
            }
        }

        #expect(try Data(contentsOf: inventoryFile) == before)
        #expect(inventory.producerRevision() == revision)
        #expect(try inventory.revokedKeyGenerations() == revoked)
    }

    @Test func committedButNotDurableRewriteRemainsReconcileable() throws {
        #if os(Windows)
        return
        #else
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HydrangeaRunnerProjectKeyStore(home: root)
        _ = try merge(
            bundle(
                producer: "producer-a", revision: 1, revisedAt: 10,
                projects: [project(projectA, [(1, 0x11)], active: 1, revisedAt: 10)]),
            into: store)
        let aggregate = root.appendingPathComponent(
            ".nucleic/hydrangea-project-keys.json")
        SecretFile.installTestingHooks(
            .init(beforeParentDirectorySync: { path in
                guard path == aggregate.path else { return }
                throw NSError(domain: "HydrangeaProjectKeyBundleStoreTests", code: 33)
            }),
            forPathPrefix: root.path)
        defer { SecretFile.installTestingHooks(nil, forPathPrefix: root.path) }

        do {
            _ = try merge(
                bundle(
                    producer: "producer-a", revision: 2, revisedAt: 20,
                    projects: [project(
                        projectA, [(1, 0x11), (2, 0x22)], active: 2, revisedAt: 20)]),
                into: store)
            Issue.record("expected a post-rename durability failure")
        } catch let error as SecretFileError {
            guard case .committedButNotDurable = error else {
                Issue.record("expected committedButNotDurable, got \(error)")
                return
            }
        }

        #expect(FileManager.default.fileExists(atPath: aggregate.path))
        #expect(store.keyBytes(projectUUID: projectA, generation: 1)
            == Data(repeating: 0x11, count: 32))
        #expect(store.keyBytes(projectUUID: projectA, generation: 2)
            == Data(repeating: 0x22, count: 32))
        #expect(store.landedProducerRevisions()["producer-a"] == 2)
        #endif
    }

    @Test func runnerStoreCrossProcessMergeRetainsBothProducers() throws {
        #if os(Windows)
        return
        #else
        if try runCrossProcessChildIfRequested() { return }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try runConcurrentChildren(
            actions: [.mergeProducerA, .mergeProducerB],
            root: root,
            testFilter:
                "HydrangeaProjectKeyBundleStoreTests.runnerStoreCrossProcessMergeRetainsBothProducers")

        let store = HydrangeaRunnerProjectKeyStore(home: root)
        #expect(store.landedProducerRevisions() == ["producer-a": 1, "producer-b": 1])
        #expect(store.keyBytes(projectUUID: projectA, generation: 1)
            == Data(repeating: 0xA1, count: 32))
        #expect(store.keyBytes(projectUUID: projectB, generation: 1)
            == Data(repeating: 0xB1, count: 32))
        #endif
    }

    @Test func producerInventoryCrossProcessRevokeAndRecordDoNotLoseState() throws {
        #if os(Windows)
        return
        #else
        if try runCrossProcessChildIfRequested() { return }
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let inventoryRoot = root.appendingPathComponent("inventory", isDirectory: true)
        let inventory = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)
        let key1 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x11, count: 32))
        let key2 = try HydrangeaCrypto.ProjectKey(bytes: Data(repeating: 0x22, count: 32))
        #expect(try inventory.recordAvailable(
            projectUUID: projectA, generation: 1, key: key1))
        #expect(try inventory.recordRotationProvisioned(
            projectUUID: projectA, generation: 2, key: key2))
        #expect(try inventory.markActive(projectUUID: projectA, generation: 2))

        try runConcurrentChildren(
            actions: [.recordGenerationThree, .revokeGenerationOne],
            root: inventoryRoot,
            testFilter:
                "HydrangeaProjectKeyBundleStoreTests.producerInventoryCrossProcessRevokeAndRecordDoNotLoseState")

        let reopened = HydrangeaProjectKeyProducerInventory(root: inventoryRoot)
        #expect(Set(try reopened.heldKeyGenerations()) == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1),
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 2),
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 3),
        ])
        #expect(try reopened.revokedKeyGenerations() == [
            HydrangeaDecryptableProjectKey(projectUUID: projectA, generation: 1)
        ])
        #endif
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
