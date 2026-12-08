import Foundation
import Testing

@testable import NucleicCore

/// Planning rejections, the copy path (copy → verify → swap → retire), the same-volume rename fast
/// path, and what a failure leaves behind — which must always be "exactly where you started".
@Suite struct StorageRelocatorTests {

    private final class Scratch {
        let root: URL
        let dataRoot: URL
        let store: StorageLocationStore
        let database: GRDBMetadataStore
        let relocator: StorageRelocator

        init(
            authorityStore: (any ProjectKeyStoreAuthorityPersistence)? = nil,
            sourceRetirementForTesting: (@Sendable (URL) throws -> Void)? = nil
        ) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("storage-relocator-tests-\(UUID().uuidString)")
            dataRoot = root.appendingPathComponent("support", isDirectory: true)
            try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
            store = StorageLocationStore(
                fileURL: dataRoot.appendingPathComponent(StorageLocationStore.fileName))
            database = try GRDBMetadataStore(
                path: dataRoot.appendingPathComponent("nucleic.sqlite").path)
            relocator = StorageRelocator(
                store: store, projectKeyAuthorityStore: authorityStore ?? database,
                sourceRetirementForTesting: sourceRetirementForTesting)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func makeDirectory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// A small tree: two files at the top, one nested, so the copy has a directory to create
        /// before it can place a file.
        @discardableResult
        func populate(_ root: URL) throws -> Int64 {
            let nested = root.appendingPathComponent("nested", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let payloads = [
                (root.appendingPathComponent("a.txt"), "alpha"),
                (root.appendingPathComponent("b.txt"), "bravo bravo"),
                (nested.appendingPathComponent("c.txt"), "charlie charlie charlie"),
            ]
            var total: Int64 = 0
            for (url, text) in payloads {
                let data = Data(text.utf8)
                try data.write(to: url)
                total += Int64(data.count)
            }
            return total
        }

        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        func contents(_ url: URL) -> String? {
            (try? Data(contentsOf: url)).flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    // MARK: Planning

    @Test func planRejectsADestinationInsideTheSource() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let inside = source.appendingPathComponent("inner", isDirectory: true)
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)

        await #expect(throws: StorageRelocationError.destinationInsideSource) {
            try await scratch.relocator.plan(
                domain: .sessions, currentRoot: source, pickedParent: inside)
        }
    }

    // MARK: The copy path

    /// Forced through the copy branch by building the plan with `isSameVolume: false`: a test can't
    /// conjure a second volume, and the copy path is the one that has to be right.
    @Test func copyVerifiesThenSwapsThenRetiresTheSource() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        try scratch.populate(source)
        let parent = try scratch.makeDirectory("external")
        let measured = try await scratch.relocator.plan(
            domain: .sessions, currentRoot: source, pickedParent: parent)
        let plan = crossVolume(measured)

        let collector = PhaseCollector()
        try await scratch.relocator.perform(
            plan, quiesce: {}, progress: { collector.append($0.phase) })
        let phases = collector.phases

        #expect(scratch.exists(plan.destination.appendingPathComponent("a.txt")))
        #expect(scratch.contents(plan.destination.appendingPathComponent("nested/c.txt"))
            == "charlie charlie charlie")
        // The original is gone only because a verified copy exists and the swap is recorded.
        #expect(!scratch.exists(source))
        #expect(try scratch.store.load()[.sessions]?.path == plan.destination.path)
        #expect(try scratch.store.load().pendingMove == nil)
        #expect(phases.contains(.verifying))
        #expect(phases.last == .finished)
    }

    // MARK: The rename fast path

    @Test("A Hydrangea authority failure leaves the old root active and destination inert")
    func authorityFailureBeforeActivationRollsBackTheMove() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        try scratch.populate(source)
        let sourceID = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: source)
        let sourceRoot = StorageVolumeIdentity.canonicalComparisonPath(for: source)
        _ = try await scratch.database.initializeProjectKeyStoreAuthority(
            canonicalRoot: sourceRoot, authorityID: sourceID)
        let failing = FailingRelocationAuthorityStore(base: scratch.database)
        let relocator = StorageRelocator(
            store: scratch.store, projectKeyAuthorityStore: failing)
        let parent = try scratch.makeDirectory("external")
        let plan = crossVolume(try await relocator.plan(
            domain: .hydrangeaStore, currentRoot: source, pickedParent: parent))

        await #expect(throws: StorageRelocationError.self) {
            try await relocator.perform(plan, quiesce: {})
        }

        #expect(scratch.exists(source.appendingPathComponent("a.txt")))
        #expect(!scratch.exists(plan.destination))
        #expect(try scratch.store.load()[.hydrangeaStore] == nil)
        #expect(try await scratch.database.projectKeyStoreAuthorityBindings() == [
            ProjectKeyStoreAuthorityBinding(
                canonicalRoot: sourceRoot, authorityID: sourceID,
                epoch: 0, state: .active)
        ])
    }

    // MARK: Adoption

    // MARK: Helpers

    /// The same plan, told it is crossing volumes — which is what selects copy-and-verify over
    /// `rename(2)`.
    private func crossVolume(_ plan: StorageRelocationPlan) -> StorageRelocationPlan {
        StorageRelocationPlan(
            domain: plan.domain, source: plan.source, destination: plan.destination,
            sourceBytes: plan.sourceBytes, sourceFileCount: plan.sourceFileCount,
            availableBytes: plan.availableBytes, isSameVolume: false, warnings: plan.warnings)
    }

    /// Progress arrives on the relocator's executor; this collects it without a data race.
    private final class PhaseCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [StorageRelocationProgress.Phase] = []

        func append(_ phase: StorageRelocationProgress.Phase) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(phase)
        }

        var phases: [StorageRelocationProgress.Phase] {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    private enum TestAuthorityFailure: Error { case injected }

    private struct FailingRelocationAuthorityStore: ProjectKeyStoreAuthorityPersistence {
        let base: GRDBMetadataStore

        func projectKeyStoreAuthorityBindings() async throws
            -> [ProjectKeyStoreAuthorityBinding]
        {
            try await base.projectKeyStoreAuthorityBindings()
        }

        func initializeProjectKeyStoreAuthority(
            canonicalRoot: String, authorityID: UUID
        ) async throws -> ProjectKeyStoreAuthorityBinding {
            try await base.initializeProjectKeyStoreAuthority(
                canonicalRoot: canonicalRoot, authorityID: authorityID)
        }

        func reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
            canonicalRoot: String, authorityID: UUID
        ) async throws -> ProjectKeyStoreAuthorityBinding {
            try await base.reactivateProjectKeyStoreAuthorityAfterVerifiedPurge(
                canonicalRoot: canonicalRoot, authorityID: authorityID)
        }

        func relocateProjectKeyStoreAuthority(
            sourceCanonicalRoot: String, sourceAuthorityID: UUID,
            destinationCanonicalRoot: String, destinationAuthorityID: UUID
        ) async throws -> ProjectKeyStoreAuthorityRelocation {
            throw TestAuthorityFailure.injected
        }

        func rollbackProjectKeyStoreAuthorityRelocation(
            _ relocation: ProjectKeyStoreAuthorityRelocation
        ) async throws {
            try await base.rollbackProjectKeyStoreAuthorityRelocation(relocation)
        }
    }
}
