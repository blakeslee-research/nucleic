import Foundation
import Testing

@testable import HydrangeaNode

@Suite("Hydrangea persistence startup gates")
struct HydrangeaPersistenceStartupGateTests {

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
