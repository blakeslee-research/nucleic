import Foundation
import HydrangeaCore
import Testing
@testable import NucleicCore

private final class PrewarmFactoryCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func hit() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@MainActor
@Suite(.serialized, .serializedHydrangeaNodeOverride, .isolatedContainerSettings)
struct PrewarmControllerReuseTests {
    @Test func reconstructUsesWarmBackendAndNilRetainsFactoryPath() async throws {
        let calls = PrewarmFactoryCounter()
        let warmCalls = PrewarmFactoryCounter()
        let fixture = try await AppStoreHydrangeaFixture(backendFactory: { _ in
            calls.hit()
            return ScriptedBackend { events, _ in
                events.emit(.runFinished(RunFinished(outcome: .completed)))
            }
        })
        defer { fixture.cleanup() }
        let project = try #require(await fixture.store.addProject(
            name: "prewarm", rootPath: fixture.repo.root, defaultBranch: "main"))
        let id = try await fixture.store.createSession(in: project, title: "warm", startRun: false)
        let session = try #require(try await fixture.database.loadSession(id: id))
        let events = try TranscriptReader(url: URL(fileURLWithPath: session.transcriptPath)).read().events
        let baseline = calls.value
        let warm = ScriptedBackend { events, _ in
            warmCalls.hit()
            events.emit(.runFinished(RunFinished(outcome: .completed)))
        }
        let controller = try #require(try fixture.store.reconstructController(
            for: session, in: project, events: events, warmedBackend: warm))
        #expect(calls.value == baseline)
        #expect(warmCalls.value == 0)
        await controller.start(prompt: AgentInput(text: "continue"))
        #expect(await hydrangeaEventually { warmCalls.value == 1 })
        await controller.shutdown()
        let cold = try #require(try fixture.store.reconstructController(
            for: session, in: project, events: events))
        #expect(calls.value == baseline + 1)
        await cold.shutdown()
    }

    @Test func unstagedLaneLeavesPolicyOnColdPath() async throws {
        AppStore.hydrangeaNodeServerDependenciesOverride = { _, live in live }
        defer { AppStore.hydrangeaNodeServerDependenciesOverride = nil }
        let fixture = try await AppStoreHydrangeaFixture()
        defer { fixture.cleanup() }
        let node = fixture.store.hydrangeaNodeForStart(additionalListeners: [])
        #expect(await node.preparedLaneMaterial(for: SessionID(rawValue: "missing")) == nil)
        await fixture.store.reconcileStandbyPrewarm()
        #expect(fixture.store.hydrangeaPrewarmIdentities.isEmpty)
    }
}
