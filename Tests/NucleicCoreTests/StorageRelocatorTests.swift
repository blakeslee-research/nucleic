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

    @Test func planMeasuresTheSourceAndOwnsANamedChildOfThePickedFolder() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let bytes = try scratch.populate(source)
        let parent = try scratch.makeDirectory("external")

        let plan = try await scratch.relocator.plan(
            domain: .hydrangeaStore, currentRoot: source, pickedParent: parent)

        // Nucleic creates and owns the child — so the tree it later deletes is one it made, and
        // picking a volume root can't make the volume root deletable.
        #expect(plan.destination.path == parent.appendingPathComponent("Nucleic Copies").path)
        #expect(plan.sourceBytes == bytes)
        #expect(plan.sourceFileCount == 3)
        #expect(!plan.isNoOp)
    }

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

    @Test func planRejectsTheCurrentLocation() async throws {
        let scratch = try Scratch()
        let parent = try scratch.makeDirectory("external")
        let source = parent.appendingPathComponent("Nucleic Chats", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)

        await #expect(throws: StorageRelocationError.destinationSameAsSource) {
            try await scratch.relocator.plan(
                domain: .sessions, currentRoot: source, pickedParent: parent)
        }
    }

    @Test func planRejectsANonEmptyDestinationItDidNotCreate() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let parent = try scratch.makeDirectory("external")
        let occupied = parent.appendingPathComponent("Nucleic Chats", isDirectory: true)
        try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: true)
        try Data("someone else's".utf8).write(to: occupied.appendingPathComponent("x"))

        await #expect(throws: StorageRelocationError.destinationOccupied(occupied.path)) {
            try await scratch.relocator.plan(
                domain: .sessions, currentRoot: source, pickedParent: parent)
        }
    }

    @Test func planAcceptsAnEmptyDestinationTheUserJustCreated() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let parent = try scratch.makeDirectory("external")
        try FileManager.default.createDirectory(
            at: parent.appendingPathComponent("Nucleic Chats"), withIntermediateDirectories: true)

        let plan = try await scratch.relocator.plan(
            domain: .sessions, currentRoot: source, pickedParent: parent)
        #expect(plan.destination.lastPathComponent == "Nucleic Chats")
    }

    @Test func planRejectsAFolderOnADriveThatIsNotThere() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let gone = URL(fileURLWithPath: "/Volumes/Gone-\(UUID().uuidString)")

        await #expect(throws: StorageRelocationError.destinationParentMissing(gone.path)) {
            try await scratch.relocator.plan(
                domain: .sessions, currentRoot: source, pickedParent: gone)
        }
    }

    @Test func returnToDefaultTargetsTheDomainsDefaultRoot() async throws {
        let scratch = try Scratch()
        let elsewhere = try scratch.makeDirectory("elsewhere")
        try scratch.populate(elsewhere)

        let plan = try await scratch.relocator.planReturnToDefault(
            domain: .sessions, currentRoot: elsewhere, dataRoot: scratch.dataRoot)

        #expect(plan.destination.path == scratch.dataRoot.appendingPathComponent("sessions").path)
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

    /// Cancelled after the journal is written and before a byte lands: the destination is discarded
    /// and the user is exactly where they started.
    @Test func cancellationDiscardsTheDestinationAndKeepsTheSource() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        try scratch.populate(source)
        let parent = try scratch.makeDirectory("external")
        let plan = crossVolume(
            try await scratch.relocator.plan(
                domain: .sessions, currentRoot: source, pickedParent: parent))

        let relocator = scratch.relocator
        let handle = Task {
            // Cancel from inside the quiesce hook: by then the journal is written and the copy
            // hasn't started, so the cancellation lands in the copy loop. `withUnsafeCurrentTask`
            // reaches this task rather than the test's.
            try await relocator.perform(
                plan, quiesce: { withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: StorageRelocationError.cancelled) { try await handle.value }

        #expect(!scratch.exists(plan.destination))
        #expect(scratch.contents(source.appendingPathComponent("a.txt")) == "alpha")
        #expect(try scratch.store.load()[.sessions] == nil)
        #expect(try scratch.store.load().pendingMove == nil)
    }

    // MARK: The rename fast path

    @Test func sameVolumeMoveRenamesRatherThanCopying() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        try scratch.populate(source)
        let parent = try scratch.makeDirectory("external")

        let plan = try await scratch.relocator.plan(
            domain: .containers, currentRoot: source, pickedParent: parent)
        #expect(plan.isSameVolume)  // one temp directory, so both sides share a volume

        try await scratch.relocator.perform(plan, quiesce: {})

        #expect(!scratch.exists(source))
        #expect(scratch.contents(plan.destination.appendingPathComponent("nested/c.txt"))
            == "charlie charlie charlie")
        #expect(try scratch.store.load()[.containers]?.path == plan.destination.path)
        #expect(try scratch.store.load().pendingMove == nil)
    }

    @Test func noOpMoveDoesNothing() async throws {
        let scratch = try Scratch()
        let source = try scratch.makeDirectory("source")
        let plan = StorageRelocationPlan(
            domain: .projects, source: source, destination: source, sourceBytes: 0,
            sourceFileCount: 0, availableBytes: 0, isSameVolume: true, warnings: [])

        try await scratch.relocator.perform(plan, quiesce: {})

        #expect(scratch.exists(source))
        #expect(try scratch.store.load().pendingMove == nil)
        #expect(try scratch.store.load()[.projects] == nil)
    }

    @Test("Hydrangea relocation retires the surviving source and installs a fresh destination authority")
    func hydrangeaRelocationRetiresSourceBeforeActivatingFreshDestination() async throws {
        let scratch = try Scratch(sourceRetirementForTesting: { _ in
            throw TestAuthorityFailure.injected
        })
        let source = try scratch.makeDirectory("source")
        try scratch.populate(source)
        let sourceID = try StorageVolumeIdentity.prepareRootAuthorityIdentifier(at: source)
        let sourceRoot = StorageVolumeIdentity.canonicalComparisonPath(for: source)
        _ = try await scratch.database.initializeProjectKeyStoreAuthority(
            canonicalRoot: sourceRoot, authorityID: sourceID)
        let parent = try scratch.makeDirectory("external")
        let plan = crossVolume(try await scratch.relocator.plan(
            domain: .hydrangeaStore, currentRoot: source, pickedParent: parent))

        try await scratch.relocator.perform(plan, quiesce: {})

        #expect(scratch.exists(source))  // injected best-effort retirement failure
        let destinationID = try #require(
            try StorageVolumeIdentity.readRootAuthorityIdentifier(at: plan.destination))
        #expect(destinationID != sourceID)
        #expect(try StorageVolumeIdentity.readRootAuthorityIdentifier(at: source) == sourceID)
        let bindings = try await scratch.database.projectKeyStoreAuthorityBindings()
        #expect(bindings.first { $0.canonicalRoot == sourceRoot }?.state == .retired)
        #expect(bindings.first {
            $0.canonicalRoot == StorageVolumeIdentity.canonicalComparisonPath(for: plan.destination)
        }?.authorityID == destinationID)
        #expect(bindings.filter { $0.state == .active }.count == 1)
        #expect(try scratch.store.load()[.hydrangeaStore]?.path == plan.destination.path)
    }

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

    @Test func adoptRecordsAndClearsALocationWithoutMovingAnything() async throws {
        let scratch = try Scratch()
        let elsewhere = try scratch.makeDirectory("elsewhere")
        try scratch.populate(elsewhere)

        try await scratch.relocator.adopt(domain: .projects, root: elsewhere)
        #expect(try scratch.store.load()[.projects]?.path == elsewhere.path)

        try await scratch.relocator.adopt(domain: .projects, root: nil)
        #expect(try scratch.store.load()[.projects] == nil)
        #expect(scratch.exists(elsewhere.appendingPathComponent("a.txt")))
    }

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
