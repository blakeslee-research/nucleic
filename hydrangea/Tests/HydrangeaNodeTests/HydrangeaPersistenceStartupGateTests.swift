import Foundation
import Testing

@testable import HydrangeaNode

@Suite("Hydrangea persistence startup gates")
struct HydrangeaPersistenceStartupGateTests {
    @Test("dispatch verifies through the coordinator while exactly seven rows remain unused")
    func dispatchPreparationAndTemporaryStateTable() async {
        let preparation = PersistencePreparationProbe(result: true)
        let serving = PersistenceServingProbe()
        let factoryProbe = PersistenceDefaultsFactoryProbe()
        let runtime = Self.runtime(
            preparation: preparation, serving: serving, factoryProbe: factoryProbe)
        let coordinator = HydrangeaPersistenceCoordinator(
            runtime: runtime, now: { Date(timeIntervalSince1970: 1_800_000_000) })

        let initial = await coordinator.statuses()
        #expect(initial.count == HydrangeaPersistenceSourceID.allCases.count)
        #expect(initial.first(where: { $0.source == .meshDispatch })?.state == .blocked)
        #expect(Set(initial.filter { $0.state == .unused }.map(\.source))
            == HydrangeaPersistenceRequirement.stage73UnusedSources)
        let initiallyVerified = await coordinator.requireVerified(.serverPrerequisites)
        #expect(!initiallyVerified)
        #expect(factoryProbe.usedCoordinatorWrapper)

        #expect(await coordinator.prepareAndRequireVerified(.serverPrerequisites))
        #expect(await preparation.callCount == 1)
        #expect(await serving.enabled)
        let final = await coordinator.statuses()
        #expect(final.first(where: { $0.source == .meshDispatch })?.state == .verified)
        #expect(Set(final.filter { $0.state == .unused }.map(\.source))
            == HydrangeaPersistenceRequirement.stage73UnusedSources)
    }

    @Test("failed preparation keeps every node lifecycle behind the closed gate")
    func wholeNodeFailureAndRetry() async {
        let preparation = PersistencePreparationProbe(result: false)
        let serving = PersistenceServingProbe()
        let runtime = Self.runtime(preparation: preparation, serving: serving)
        let harness = NodeTestRuntime(persistenceRuntime: runtime)
        let node = harness.makeNode(enabled: [.lan])

        await node.start()
        var snapshot = harness.snapshot()
        #expect(snapshot.hosts.isEmpty)
        #expect(snapshot.storeInstanceCount == 0)
        #expect((await node.diagnostics.serverSnapshot()).state == .off)
        #expect((await node.diagnostics.clientSnapshot()).state == .off)
        #expect((await node.diagnostics.durabilitySnapshot()).state == .off)
        #expect((await node.diagnostics.persistenceStatus(for: .meshDispatch))?.state == .failed)
        #expect(!(await serving.enabled))

        await node.restartTransports(NodeTestRuntime.selection([.relay]))
        await node.stop()
        await node.start()
        snapshot = harness.snapshot()
        #expect(snapshot.hosts.isEmpty)
        #expect(snapshot.storeInstanceCount == 0)
        #expect(await preparation.callCount == 3)
        #expect(await serving.disableCount == 3)
        await node.stop()
    }

    @Test("start, restart, and desired-running stop-start share one preparation")
    func lifecycleInterleavingIsSingleFlight() async {
        let suspension = NodeTestSuspensionGate()
        let preparation = PersistencePreparationProbe(result: true, suspension: suspension)
        let serving = PersistenceServingProbe()
        let runtime = Self.runtime(preparation: preparation, serving: serving)
        let harness = NodeTestRuntime(persistenceRuntime: runtime)
        let node = harness.makeNode(enabled: [.lan])

        let firstStart = Task { await node.start() }
        await suspension.waitUntilReached()
        let restart = Task {
            await node.restartTransports(NodeTestRuntime.selection([.lan]))
        }
        await node.stop()
        let secondStart = Task { await node.start() }

        await Task.yield()
        #expect(await preparation.callCount == 1)
        #expect(harness.snapshot().hosts.isEmpty)
        #expect((await node.diagnostics.durabilitySnapshot()).state == .off)

        await suspension.release()
        await firstStart.value
        await restart.value
        await secondStart.value

        #expect(await preparation.callCount == 1)
        #expect(harness.snapshot().committedGenerationIDs.count == 1)
        #expect((await node.diagnostics.persistenceStatus(for: .meshDispatch))?.state == .verified)
        await node.stop()
    }

    @Test("the lifecycle guard is the first statement and all five call sites stay enumerated")
    func staticLifecycleAndProductionConstructionPins() throws {
        let roots = Self.ancestorDirectories(of: URL(fileURLWithPath: #filePath))
        let lifecycleFiles = Self.existingFiles(
            roots: roots,
            relativePaths: [
                "hydrangea/Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift",
                "Sources/HydrangeaNode/Server/HydrangeaServerLifecycle.swift",
                "Sources/NucleicCore/Node/Server/HydrangeaServerLifecycle.swift",
            ])
        let nodeFiles = Self.existingFiles(
            roots: roots,
            relativePaths: [
                "hydrangea/Sources/HydrangeaNode/HydrangeaNode.swift",
                "Sources/HydrangeaNode/HydrangeaNode.swift",
                "Sources/NucleicCore/Node/HydrangeaNode.swift",
            ])
        #expect(!lifecycleFiles.isEmpty)
        #expect(lifecycleFiles.count == nodeFiles.count)

        let firstStatement =
            "func reconcileServerIfNeeded() async {\n"
            + "        guard await persistenceCoordinator.prepareAndRequireVerified"
            + "(.serverPrerequisites) else { return }"
        for file in lifecycleFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(source.contains(firstStatement), "guard moved in \(file.path)")
        }
        for file in nodeFiles {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(Self.occurrences(of: "await reconcileServerIfNeeded()", in: source) == 5)
            #expect(Self.callCount(
                in: source, from: "public func start() async {",
                to: "public func stop() async {") == 1)
            #expect(Self.callCount(
                in: source, from: "public func stop() async {",
                to: "public func restartTransports") == 1)
            #expect(Self.callCount(
                in: source, from: "public func restartTransports",
                to: "public func openPairingWindow") == 2)
            #expect(Self.callCount(
                in: source, from: "public func resetIdentityAndPairings()",
                to: "\n}\n\npublic extension HydrangeaNode {") == 1)
        }

        let appStores = Self.existingFiles(
            roots: roots, relativePaths: ["Sources/NucleicCore/AppStore.swift"])
        #expect(!appStores.isEmpty)
        for file in appStores {
            let source = try String(contentsOf: file, encoding: .utf8)
            let compact = source.replacingOccurrences(
                of: "\\s+", with: " ", options: .regularExpression)
            #expect(compact.contains(
                "defaults: .standard, domainName: requiredBundleIdentifier"))
            #expect(compact.contains("legacyPortFactory: { verifyingDefaults in"))
            #expect(compact.contains("verifyingDefaults: verifyingDefaults"))
            #expect(!source.contains("prepareHydrangeaDispatchStore"))
        }
    }

    private static func runtime(
        preparation: PersistencePreparationProbe,
        serving: PersistenceServingProbe,
        factoryProbe: PersistenceDefaultsFactoryProbe? = nil
    ) -> HydrangeaPersistenceRuntime {
        let domainName = "HydrangeaPersistenceStartupGateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domainName)!
        let wrapper = HydrangeaVerifyingUserDefaults(
            defaults: defaults, domainName: domainName)
        factoryProbe?.expectedDefaults = defaults
        return HydrangeaPersistenceRuntime(
            verifyingDefaults: wrapper,
            legacyPortFactory: { injected in
                factoryProbe?.record(injected)
                return EmptyLegacyPersistencePort()
            },
            dispatchPreparation: HydrangeaPersistencePreparation(
                prepare: { await preparation.preparePersistence() }),
            dispatchServingGate: HydrangeaPersistenceServingControl(
                enable: { await serving.enablePersistenceServing() },
                disable: { await serving.disablePersistenceServing() },
                isEnabled: { await serving.isPersistenceServingEnabled() }))
    }

    private static func ancestorDirectories(of file: URL) -> [URL] {
        var cursor = file.deletingLastPathComponent()
        var packageRoot: URL?
        while true {
            let package = cursor.appendingPathComponent("Package.swift")
            let git = cursor.appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: git.path) { return [cursor] }
            if packageRoot == nil, FileManager.default.fileExists(atPath: package.path) {
                packageRoot = cursor
            }
            let parent = cursor.deletingLastPathComponent()
            guard parent.path != cursor.path else {
                return packageRoot.map { [$0] } ?? []
            }
            cursor = parent
        }
    }

    private static func existingFiles(roots: [URL], relativePaths: [String]) -> [URL] {
        var seen: Set<String> = []
        var result: [URL] = []
        for root in roots {
            for relativePath in relativePaths {
                let candidate = root.appendingPathComponent(relativePath)
                guard FileManager.default.fileExists(atPath: candidate.path),
                    seen.insert(candidate.standardizedFileURL.path).inserted
                else { continue }
                result.append(candidate)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    private static func occurrences(of needle: String, in source: String) -> Int {
        source.components(separatedBy: needle).count - 1
    }

    private static func callCount(
        in source: String, from start: String, to end: String
    ) -> Int {
        guard let startRange = source.range(of: start),
            let endRange = source.range(of: end, range: startRange.upperBound..<source.endIndex)
        else { return -1 }
        return occurrences(
            of: "await reconcileServerIfNeeded()",
            in: String(source[startRange.lowerBound..<endRange.lowerBound]))
    }
}

private actor PersistencePreparationProbe {
    private let result: Bool
    private let suspension: NodeTestSuspensionGate?
    private(set) var callCount = 0

    init(result: Bool, suspension: NodeTestSuspensionGate? = nil) {
        self.result = result
        self.suspension = suspension
    }

    func preparePersistence() async -> Bool {
        callCount += 1
        if let suspension { await suspension.wait() }
        return result
    }
}

private actor PersistenceServingProbe {
    private(set) var enabled = false
    private(set) var disableCount = 0

    func enablePersistenceServing() {
        enabled = true
    }

    func disablePersistenceServing() {
        enabled = false
        disableCount += 1
    }

    func isPersistenceServingEnabled() -> Bool {
        enabled
    }
}

private final class PersistenceDefaultsFactoryProbe: @unchecked Sendable {
    private let lock = NSLock()
    var expectedDefaults: UserDefaults?
    private var matched = false

    var usedCoordinatorWrapper: Bool {
        lock.lock()
        defer { lock.unlock() }
        return matched
    }

    func record(_ wrapper: HydrangeaVerifyingUserDefaults) {
        lock.lock()
        defer { lock.unlock() }
        matched = wrapper.defaults === expectedDefaults
    }
}

private struct EmptyLegacyPersistencePort: HydrangeaLegacyPersistencePort {
    func readDocument(for source: HydrangeaPersistenceSourceID) async throws -> Data? {
        nil
    }

    func replaceDocument(
        _ document: Data?, for source: HydrangeaPersistenceSourceID
    ) async throws {}
}
