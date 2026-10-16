import Foundation
import Testing

@testable import NucleicCore

/// A container VM's gate RPCs, faked: records every applied plan and answers with a canned result.
private final class FakeGateTransport: HydrangeaGateTransport, @unchecked Sendable {
    let generationID: String
    private let lock = NSLock()
    private var applied: [HydrangeaGatePlan] = []
    private let result: HydrangeaGateApplyResult

    init(generation: String = "g1", result: HydrangeaGateApplyResult) {
        generationID = generation
        self.result = result
    }

    var plans: [HydrangeaGatePlan] { lock.withLock { applied } }

    func apply(_ plan: HydrangeaGatePlan) async throws -> HydrangeaGateApplyResult {
        lock.withLock { applied.append(plan) }
        return result
    }

    func events(onBatch: @Sendable @escaping ([HydrangeaGateRawEvent]) async -> Void) async throws {}
}

/// Kernel gate G3: the app's side of the SDK's gate coordinator (C1 W3). The coordinator's own
/// behaviour (pushes, exec bindings, availability, events, the kill switch) is tested in the SDK
/// (hydrangea/Tests/HydrangeaWorkspacesTests/Gate/); here, what the app supplies it: one
/// coordinator owned through the workspace host instead of `.shared`, the app's scratch-box names,
/// and the mode setting.
@Suite struct HydrangeaGateCoordinatorTests {
    private let a = SessionID(rawValue: "AAAAAAAA-1111-0000-0000-000000000001")

    private static let supported = HydrangeaGateApplyResult(supported: true, registeredSubjects: 1, mode: "observe")

    /// Every host value the app builds reaches the same coordinator, and it is the engine's exec gate.
    @Test func everyHostValueSharesOneCoordinator() {
        let first = NucleicWorkspaceHost()
        let second = NucleicWorkspaceHost(onSharedWorkspaceRemoved: { _ in })
        #expect(first.gateCoordinator === second.gateCoordinator)
        #expect(first.gateCoordinator === NucleicWorkspaceHost.gateCoordinator)
        #if canImport(Containerization)
        #expect((first.execGate as? HydrangeaGateCoordinator) === NucleicWorkspaceHost.gateCoordinator)
        #endif
    }

    /// The app's convenience coordinator classifies the app's scratch-box names, so a session-kind
    /// start under `nucleic-scr-<short>-…` is gated as its owner's scratch box.
    @Test func appCoordinatorClassifiesTheAppScratchNames() async {
        let gate = HydrangeaGateCoordinator(lockDebounce: .milliseconds(10), mode: { .observe })
        let owner = a
        await gate.install(HydrangeaGateProviders(
            lockState: { [] },
            session: { sid in
                .init(sessionID: sid, lockIdentity: sid, worktree: "/ctl/wt/a", gitDir: nil, domain: "dev")
            },
            scratchOwner: { short in short == owner.short.lowercased() ? owner : nil }))
        let fake = FakeGateTransport(result: Self.supported)
        await gate.containerRunning(
            .init(containerID: "phys-scr", logicalName: "nucleic-scr-aaaaaaaa-box", kind: .session,
                  writableMounts: ["/ctl/wt/a"]),
            transport: fake)
        #expect(fake.plans.last?.bindings == [
            .init(containerID: "phys-scr", execID: nil, subjectID: HydrangeaGateSubject.id(for: a)),
        ])
        #expect(await gate.status(container: "phys-scr") == .active(mode: "observe", subjects: 1))
    }

    /// Without an explicit mode the app's coordinator reads `nucleic.container.kernelGateMode`.
    @Test func appCoordinatorReadsTheModeSetting() async {
        let suite = "hydrangea-gate-coordinator-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite)!
        defer { store.removePersistentDomain(forName: suite) }
        store.set("off", forKey: ContainerServiceSettings.kernelGateModeKey)
        await ContainerServiceSettings.withDefaults(store) {
            let gate = HydrangeaGateCoordinator()
            let fake = FakeGateTransport(
                result: .init(supported: true, registeredSubjects: 0, mode: "off"))
            await gate.containerRunning(
                .init(containerID: "phys-1", logicalName: "nucleic-control", kind: .session,
                      writableMounts: []),
                transport: fake)
            // Off lands before any delegate is installed: the kill switch works regardless.
            #expect(fake.plans == [HydrangeaGatePlan(mode: .off)])
            #expect(await gate.status(container: "phys-1") == .disabled)
        }
    }
}
